/// Live integration test of the MtpClient facade. Skipped without credentials.
module integration;

import tgng.mtp.api: decodeAuthSentCode, encodeAuthSendCode, encodeAuthSignIn,
	encodeUsersGetUsersSelf, decodeFirstUser;
import tgng.mtp.client: ClientOptions, MtpClient;
import tgng.mtp.state: SessionState;

import std.conv: to;
import std.file: exists, readText;
import std.process: environment;
import std.stdio: readln, stderr, stdout, writeln;
import std.string: indexOf, lastIndexOf, splitLines, strip;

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
    auto apiId = environment.get("TG_API_ID");
    auto apiHash = environment.get("TG_API_HASH");
    auto phone = environment.get("TG_PHONE");
    if (apiId.length == 0 || apiHash.length == 0 || phone.length == 0)
    {
        stderr.writeln("integration test skipped: TG_API_ID, TG_API_HASH or TG_PHONE is empty");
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
    opts.socksHost = environment.get("TG_PROXY_HOST");
    opts.socksPort = opts.socksHost.length > 0 ? environment.get("TG_PROXY_PORT", "9050").to!ushort : 0;
    opts.mtproxyUrl = environment.get("TG_MTPROXY_URL");
    if (opts.mtproxyUrl.length == 0)
    {
        auto proxy = environment.get("TG_PROXY");
        if (proxy.indexOf("proxy?") >= 0)
            opts.mtproxyUrl = proxy;
        else if (proxy.length > 0)
        {
            auto colon = proxy.lastIndexOf(':');
            if (colon > 0)
            {
                opts.socksHost = proxy[0 .. colon];
                opts.socksPort = proxy[colon + 1 .. $].to!ushort;
            }
        }
    }
    if (opts.mtproxyUrl.length > 0 && opts.socksHost.length == 0)
    {
        opts.socksHost = "127.0.0.1";
        opts.socksPort = 9050;
    }

    auto client = new MtpClient(opts);
    client.connect();
    writeln("connected to DC ", client.activeDc);

    auto code = environment.get("TG_CODE");
    auto sent = client.invoke(encodeAuthSendCode(phone, opts.config.apiId, opts.config.apiHash));
    auto sentCode = decodeAuthSentCode(sent);
    writeln("code sent on DC ", client.activeDc, ", type ", sentCode.typeId,
        ", hash ", sentCode.phoneCodeHash);
    stdout.flush();

    if (code.length == 0)
    {
        stderr.write("code: ");
        stderr.flush();
        code = readln().strip;
    }
    if (code.length == 0)
    {
        auto state = SessionState.deserialize(client.exportState().serialize());
        writeln("no code given, stopping after sendCode (state for DC ", state.dcId, ")");
        return;
    }

    client.invoke(encodeAuthSignIn(phone, sentCode.phoneCodeHash, code));
    auto me = decodeFirstUser(client.invoke(encodeUsersGetUsersSelf()));
    auto state = SessionState.deserialize(client.exportState(me.id).serialize());
    writeln("signed in as ", me.username, " (id ", me.id, "), state DC ", state.dcId);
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
