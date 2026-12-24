/// Live integration test of the MtpClient facade over SOCKS5. Skipped without credentials.
module integration;

import tgng.mtp.api: SentCode, decodeAuthSentCode, encodeAuthSendCode, encodeAuthSignIn,
	encodeUsersGetUsersSelf, decodeFirstUser;
import tgng.mtp.client: ClientOptions, MtpClient;
import tgng.mtp.crypto: AesCtr, hmacSha256, randomBytes, sha256;
import tgng.mtp.state: SessionState, serializedSessionStateSize;

import core.sys.posix.sys.stat: chmod;
import std.conv: octal, to;
import std.file: exists, read, readText, write;
import std.process: environment, execute;
import std.stdio: readln, stderr, stdout, writeln;
import std.string: indexOf, lastIndexOf, splitLines, strip, toStringz;

void main()
{
    auto envFile = environment.get("TG_ENV_FILE");
    if (envFile.length == 0)
        envFile = exists("mtp/.env") ? "mtp/.env" : ".env";

    if (!loadEnv(envFile))
    {
        stderr.writeln("integration test skipped: ", envFile, " not found");
        return;
    }
    auto secretsFile = environment.get("TG_SECRETS_FILE");
    if (secretsFile.length > 0)
        loadEnv(secretsFile);
    auto apiId = environment.get("TG_API_ID");
    auto apiHash = environment.get("TG_API_HASH");
    auto phone = environment.get("TG_PHONE");
    auto botToken = environment.get("TG_BOT_TOKEN");
    if (apiId.length == 0 || apiHash.length == 0
        || (phone.length == 0 && botToken.length == 0))
    {
        stderr.writeln("integration test skipped: credentials are empty");
        return;
    }

    ClientOptions opts;
    opts.config.apiId = apiId.to!int;
    opts.config.apiHash = apiHash;
    opts.config.deviceModel = environment.get("TG_DEVICE_MODEL", "desktop");
    opts.config.systemVersion = environment.get("TG_SYSTEM_VERSION", "linux");
    opts.config.appVersion = environment.get("TG_APP_VERSION", "1.0");
    opts.config.systemLangCode = environment.get("TG_SYSTEM_LANG_CODE", "en");
    opts.config.langPack = environment.get("TG_LANG_PACK", "");
    opts.config.langCode = environment.get("TG_LANG_CODE", "en");
    auto proxy = environment.get("TG_PROXY");
    if (proxy.length > 0)
    {
        auto colon = proxy.lastIndexOf(':');
        if (colon > 0)
        {
            opts.socksHost = proxy[0 .. colon];
            opts.socksPort = proxy[colon + 1 .. $].to!ushort;
        }
    }

    auto stateKey = environment.get("TG_STATE_KEY");
    auto stateFile = environment.get("TG_STATE_FILE",
        "/var/tmp/opencode/tgng-state.bin");
    if (stateKey.length > 0 && exists(stateFile))
    {
        opts.state = loadState(stateFile, stateKey);
        opts.hasState = true;
        writeln("resumed session state for DC ", opts.state.dcId);
    }

    auto client = new MtpClient(opts);
    client.connect();
    writeln("connected to DC ", client.activeDc);
    auto dumpPassword = environment.get("TG_DUMP_PASSWORD");
    if (dumpPassword.length > 0)
    {
        import tgng.mtp.api: encodeAccountGetPassword;
        auto raw = client.invoke(encodeAccountGetPassword());
        write(dumpPassword, raw);
        import tgng.mtp.srp: parseAccountPassword;
        import tgng.mtp.crypto: sha256;
        import std.digest: toHexString;
        auto info = parseAccountPassword(raw);
        stderr.writeln("D g=", info.algo.g, " srp_id=", info.srpId,
            " salt1=", toHexString(sha256(info.algo.salt1)[])[0 .. 16],
            " salt2=", toHexString(sha256(info.algo.salt2)[])[0 .. 16],
            " B=", toHexString(sha256(info.srpB)[])[0 .. 16],
            " p=", toHexString(sha256(info.algo.p)[])[0 .. 16]);
        auto pwdText = environment.get("TG_PASSWORD");
        if (pwdText.length > 0)
        {
            import tgng.mtp.srp: computeCheckPassword;
            auto check = computeCheckPassword(pwdText, info);
            stderr.writeln("D A=", toHexString(sha256(check[20 .. 276])[])[0 .. 16],
                " M1=", toHexString(check[280 .. 312])[0 .. 16],
                " len=", check.length);
        }
        writeln("account.password dumped: ", raw.length, " bytes");
        return;
    }

    if (environment.get("TG_FINISH_2FA").length > 0)
    {
        client.checkPassword(environment.get("TG_PASSWORD"));
        client.syncUpdates();
        auto me = decodeFirstUser(client.invoke(encodeUsersGetUsersSelf()));
        saveState(stateFile, stateKey, client.exportState(me.id));
        writeln("signed in as ", me.username, " (id ", me.id, ") on DC ", client.activeDc);
        return;
    }

    if (environment.get("TG_QR_LOGIN").length > 0)
    {
        client.waitForLoginToken(delegate(string url) {
            import std.file: write;
            write("/var/tmp/opencode/tgng-qr.txt", url);
            auto r = execute(["qrencode", "-o", "/var/tmp/opencode/tgng-qr.png", url]);
            writeln(r.status == 0
                ? "QR PNG: /var/tmp/opencode/tgng-qr.png"
                : "qrencode failed; URL written to /var/tmp/opencode/tgng-qr.txt");
            stdout.flush();
        });
        try
            client.syncUpdates();
        catch (Exception e)
        {
            if (e.msg != "SESSION_PASSWORD_NEEDED")
                throw e;
            auto cloudPassword = environment.get("TG_PASSWORD");
            if (cloudPassword.length == 0)
            {
                writeln("2FA password needed after QR login");
                return;
            }
            client.checkPassword(cloudPassword);
            client.syncUpdates();
        }
        auto me = decodeFirstUser(client.invoke(encodeUsersGetUsersSelf()));
        saveState(stateFile, stateKey, client.exportState(me.id));
        writeln("signed in as ", me.username, " (id ", me.id, ") on DC ", client.activeDc);
        return;
    }

    if (botToken.length > 0)
    {
        client.importBotAuthorization(botToken);
        client.syncUpdates();
        auto me = decodeFirstUser(client.invoke(encodeUsersGetUsersSelf()));
        saveState(stateFile, stateKey, client.exportState(me.id));
        writeln("signed in as bot @", me.username, " on DC ", client.activeDc);
        return;
    }

    auto code = environment.get("TG_CODE");
    auto sentCode = SentCode.init;
    auto codeHash = environment.get("TG_CODE_HASH");
    if (codeHash.length > 0)
    {
        sentCode.phoneCodeHash = codeHash;
        writeln("using phone_code_hash from TG_CODE_HASH on DC ", client.activeDc);
    }
    else
    {
        auto sent = client.invoke(encodeAuthSendCode(phone, opts.config.apiId, opts.config.apiHash));
        sentCode = decodeAuthSentCode(sent);
        writeln("code sent on DC ", client.activeDc, ", type ", sentCode.typeId,
            ", hash ", sentCode.phoneCodeHash);
        stdout.flush();
        if (environment.get("TG_SEND_CODE_ONLY").length > 0)
            return;
    }

    if (code.length == 0)
    {
        stderr.write("code: ");
        stderr.flush();
        code = readln().strip;
    }
    if (code.length == 0)
    {
        saveState(stateFile, stateKey, client.exportState());
        writeln("no code given, stopping after sendCode (state for DC ",
            client.activeDc, ")");
        return;
    }

    try
        client.invoke(encodeAuthSignIn(phone, sentCode.phoneCodeHash, code));
    catch (Exception e)
    {
        if (e.msg != "SESSION_PASSWORD_NEEDED")
            throw e;
        auto cloudPassword = environment.get("TG_PASSWORD");
        if (cloudPassword.length == 0)
        {
            writeln("2FA password needed (set TG_PASSWORD to finish login)");
            saveState(stateFile, stateKey, client.exportState());
            return;
        }
        client.checkPassword(cloudPassword);
    }
    client.syncUpdates();
    auto me = decodeFirstUser(client.invoke(encodeUsersGetUsersSelf()));
    saveState(stateFile, stateKey, client.exportState(me.id));
    writeln("signed in as ", me.username, " (id ", me.id, ") on DC ", client.activeDc);
}

private void saveState(string path, string keyText, const(SessionState) state)
{
    if (keyText.length == 0)
        return;
    auto key = sha256(cast(const(ubyte)[]) keyText);
    ubyte[16] nonce = void;
    randomBytes(nonce[]);
    auto plain = state.serialize();
    auto cipher = plain.dup;
    AesCtr ctr;
    ctr.init(key[], nonce[]);
    ctr.apply(cipher);
    auto tag = hmacSha256(key[], nonce[] ~ cipher);

    auto file = new ubyte[16 + cipher.length + tag.length];
    file[0 .. 16] = nonce[];
    file[16 .. 16 + cipher.length] = cipher;
    file[16 + cipher.length .. $] = tag[];
    write(path, file);
    chmod(toStringz(path), octal!"600");
}

private SessionState loadState(string path, string keyText)
{
    auto file = cast(const(ubyte)[]) read(path);
    const expectedSize = 16 + serializedSessionStateSize + 32;
    if (file.length != expectedSize)
        throw new Exception("invalid state file size");
    auto key = sha256(cast(const(ubyte)[]) keyText);
    auto tag = hmacSha256(key[], file[0 .. $ - 32]);
    if (tag[] != file[$ - 32 .. $])
        throw new Exception("state file integrity check failed");
    ubyte[16] nonce = file[0 .. 16];
    auto cipher = file[16 .. $ - 32].dup;
    AesCtr ctr;
    ctr.init(key[], nonce[]);
    ctr.apply(cipher);
    return SessionState.deserialize(cipher);
}

/// Reads KEY=VALUE lines, leaving already set variables untouched.
private bool loadEnv(string path)
{
    if (!exists(path))
        return false;

    foreach (line; readText(path).splitLines)
    {
        auto text = line.strip;
        if (text.length == 0 || text[0] == '#')
            continue;
        auto eq = text.indexOf('=');
        if (eq <= 0)
            continue;
        auto key = text[0 .. eq].strip;
        if (environment.get(key).length == 0)
            environment[key] = text[eq + 1 .. $].strip;
    }
    return true;
}
