# План: совместимость `tgng:mtp` с официальным Telegram Desktop

## Цель и границы

Замена сетевой библиотеки Telegram на свою (`tgng:mtp`) для использования в собственном клиенте.
Цель - не клон GUI, а сетевой слой, который ведёт себя как официальный клиент на уровне MTProto:
тот же layer, тот же формат `initConnection`, поддержка рабочих MTProto-прокси, корректная
долгоживущая сессия, сохранение ключей и машина состояний обновлений.

Входит в план: транспорт, handshake, крипта, сессионный/служебный слой, API-слой, updates,
публичный интерфейс для приложения.
Не входит: Qt/GUI, звонки (tgcalls/WebRTC), медиастриминг, стикеры/эмодзи/TON Connect.

Работы ведутся внутри `mtp/` по правилам `mtp/AGENTS.md`: ничего не менять снаружи `mtp/`,
не коммитить реальные `api_id`/`api_hash`, номера и ключи сессий.

## Эталон и снятые факты

Эталон: `/home/denizzz/Telegram/Telegram` (ELF, stripped, но сохранены C++ typeinfo и пути исходников),
версия из `/home/denizzz/.TelegramDesktop/log.txt`: `Launched version: 7005004` (7.0.5).

- API layer **237** (`0xed`): `movl $0xed` перед `0xda9b0d0d` (`invokeWithLayer`) по `0x48f1f0d`, `0x48f3b67`.
- Публичные desktop-креды: `api_id` 2040, `api_hash` `b18441a1ff607e10a989891a5462e627` (`.rodata` `0xe0f9380`).
- Модули эталона: `/usr/src/tdesktop/Telegram/SourceFiles/mtproto/*.cpp` (33 файла: `session_private.cpp`,
  `connection_tcp.cpp`, `connection_http.cpp`, `connection_resolving.cpp`, `mtproto_dc_options.cpp`,
  `mtproto_proxy_data.cpp`, `details/mtproto_bound_key_creator.cpp`, `details/mtproto_dc_key_binder.cpp`,
  `details/mtproto_domain_resolver.cpp`, `details/mtproto_rsa_public_key.cpp`, `web_proxy/*` и др.).
- Транспортные версии: `MTP::details::TcpConnection::Protocol::Version0`, `Version1`, `VersionD`
  (abridged `0xef`, intermediate `0xeeeeeeee`, padded intermediate `0xdddddddd`).
- Прокси: `MTP::ProxyData::Type` (`None`, `Socks5`, `Mtproto`, `Web`), `MTP::WebProxy::Frame`,
  `TlsSocket`, `HttpConnection`, `DomainResolver`, `SpecialConfigRequest`, `Dcenter`.
- DC-обнаружение: DoH через `dns.google.com` и `mozilla.cloudflare-dns.com`, записи
  `.tdesktop-endpoints` формата `dcId host port [tcpo_only] [media_only]`, IPv6.
- Ключи: в логе `MTP Info: read keys, current: 5, to destroy: 0`, файл `tdata/key_datas`;
  есть временные ключи, `destroy_auth_key`, CDN-ключи, `MTPDinputClientProxy`, `MTPDhelp_configSimple`.
- Сессия: `MTP::Instance`, `Session`, `SessionPrivate`, `Sender`, `ConcurrentSender`, `DedicatedLoader`,
  `MSG_WAIT_*`, `ping_delay_disconnect`, `Removing old container with resending`.

Текущее состояние `tgng:mtp` зафиксировано в `PLAN.md` и `source/tgng/mtp/*.d`.

## Этап 1. Корректность долгоживущей сессии (приоритет 1)

Без этого поддержка прокси и layer не даёт надёжной работы.

- [x] Подключить `RpcQueue.takeAcks()` (`rpc.d:265-273`) в `MtpConnection._flush`:
  `msgs_ack` как non-content-related сообщение (`seq_no = 2n`) в контейнере со следующим
  запросом. Входящий `msgs_ack` разбирается в `dispatch.d`.
- [x] Починить `bad_msg_notification`: `applyBadMsg` (`rpc.d`) помечает запрос на resend
  вместо удаления из `pending`, дублей не возникает.
- [x] Вызывать `dueResends` (`rpc.d`), подключить `IncomingFilter` (`rpc.d`)
  и `dispatch.d` к живому приёму; `dispatch` принимает `ref RpcQueue`, `serverTime`
  берётся из `msg_id` без лишнего деления на 1000.
- [x] Добавить `ping_delay_disconnect`, `readTimeout` и `operationTimeout`,
  `TimedTransport.waitForData`, `reconnect(DhTransport)` с немедленным resend.
  Per-write timeout в vibe-core отсутствует, запись ограничена общим deadline операции.
- [x] Заменить один синхронный `invoke()` на `send` + `pump`/`waitFor` с очередью
  ответов и `takeUpdates()`; keepalive не блокирует чтение дольше своего интервала.
- [x] Тесты: acks уходят после входящего сообщения; `bad_msg` не создаёт дублей;
  resend сохраняет исходный `msg_id`; filter отсекает старые/дубликаты;
  pong/ping, updates и reconnect покрыты юнит-тестами (`dub test`: 18 модулей).

## Этап 2. Идентичность клиента и layer (приоритет 1)

- [x] `api.d`: `mtprotoLayer = 237`, сверен с эталоном; обновить генератор `tools/gen_schema.py`
  (теперь включаются имена с пространствами имён) и перегенерировать `schema.d`: 2559 конструкторов
  вместо 1369, включая конструкторы layer 237.
- [x] `encodeInitConnection` (`api.d`): поддержаны флаги `InputClientProxy`
  (`inputClientProxy#75588b3f`, бит 0) и `params:JSONValue` (бит 1), старый overload сохранён.
- [x] Введена `ClientConfig` (`apiId`, `apiHash`, device/app строки, `ClientProxy`),
  используется в `probe.d` и `integration.d`; реальные креды хранятся только вне репозитория.
- [x] Тесты: байтовый каркас `invokeWithLayer(237, initConnection(flags, ..., proxy, params, query))`;
  живой прогон `probe` и `integration` на layer 237 через Tor прошёл (help.getConfig, sendCode, миграция DC).

## Этап 3. Транспорт и прокси (приоритет 2)

- [x] `obfuscated.d`: режим секрета по спецификации obfuscated2 и `connection_tcp.cpp`
  эталона: `SHA256(init[8..40] ~ secret)` / `SHA256(reversed[8..40] ~ secret)`,
  `AesCtr` с IV из `init[40..56]` / `reversed[40..56]`, маркер `0xdddddddd` и `dcId`
  в зашифрованных байтах 56..64 заголовка. Старый режим без секрета сохранён.
- [x] Форматы секретов сверены с `mtproto_proxy_data.cpp` и `connection_tcp.cpp` 7.0.5:
  16 байт, `dd` + 16 байт, `ee` + 16 байт + опциональный домен, в hex или base64url.
  `proxy.d` декодирует все три формата в 16-байтный ключ; для `ee` + домен
  требуется fake TLS (отложено решением «TCP + SOCKS5 + MTProxy secret»),
  для `dd` и 16-байтного секрета достаточно padded intermediate.
- [x] `framing.d`: `FramingKind.paddedIntermediate` (`0xdddddddd`), сброс 0..15 байт
  транспортного паддинга при чтении.
- [x] `proxy.d` + `integration.d`: парсер `t.me/proxy?server=...&port=...&secret=...`,
  `TG_MTPROXY_URL`, опциональный SOCKS5-туннель, `ClientConfig.proxy` в `initConnection`.
- [x] DC-обнаружение: `dcoptions.d` парсит `config#cc1a241e`, `updateDcOptions`,
  `help.configSimple` (IPv4/IPv6, media/cdn/tcpo), `selectDcOption` выбирает endpoint;
  `integration.d` использует найденные хосты при миграции. DoH `.tdesktop-endpoints`
  не потребовался для старта (первый коннект по захардкоженному хосту).
- [x] Не входит в первую версию: `HttpConnection`, fake TLS, Web/WSS-прокси
  (`MTP::WebProxy::Frame` + подтверждение через WebView в эталоне).
- [x] Тесты: 20 модулей проходят; живой прогон `integration` через Tor проверил
  `help.getConfig` (19 dc_options), миграцию на найденный хост DC 1 и `auth.sendCode`.
  Живой прогон через `ee`+домен прокси из `telegram_proxy_working.txt` требует fake TLS;
  `dd`-прокси из списка были недоступны через Tor.

## Этап 4. Ключи и состояние сессии (приоритет 3)

- [x] `state.d`: `SessionState` (`dcId`, `authKey`, `authKeyId`, `serverSalt`, `timeOffset`,
  `userId`, версия и SHA-256 целостность), `serialize`/`deserialize` без файлового I/O.
  `MtpConnection.exportState` и конструктор из состояния; клиент сам шифрует байты
  и пишет файл с правами `0600` (корневой `PLAN.md` §6).
- [x] `destroy_auth_key`, `get_future_salts`, разбор `future_salts` и ответов
  `destroy_auth_key_ok/none/fail`; при подтверждении удаления ключ очищается, сессия закрывается.
- [x] Временные ключи: `p_q_inner_data_temp_dc`, `auth.bindTempAuthKey` с
  `bind_auth_key_inner`, зашифрованным постоянным ключом по MTProto 1.0
  (`encryptMessageV1`, SHA-1 msg_key и KDF1); `performHandshake` принимает
  `expiresIn` и набор RSA-ключей с выбором по фингерпринту из `resPQ`.
- [ ] Не входит в первую версию: CDN-ключи и CDN-загрузка (нужны только для файлов через CDN).
- [x] Тесты: 21 модуль проходит; живой прогон `probe` с `MTP_TEMP_KEY=1` подтвердил
  временный ключ (`expiresIn=3600`) и успешный `auth.bindTempAuthKey`.

## Этап 5. API-слой и обновления для своего клиента (приоритет 3)

- [x] Авторизация: кодеки `auth.sendCode`/`signIn`, `account.getPassword`,
  `auth.checkPassword` (SRP), `auth.exportLoginToken`/`importLoginToken` (QR);
  `MtpConnection.exportAuthorization`/`importAuthorization`, `DcMigrationException`
  с `targetDc` при `*_MIGRATE_x` и повтор при `FLOOD_WAIT_x` (`invoke(..., true)`).
  Вычисление SRP и ввод кода - ответственность приложения.
- [x] `updates.d`: `UpdateTracker` ведёт `pts`/`qts`/`date`/`seq` и `pts` каналов,
  разбирает `updates`/`updateShort`/`updatesTooLong`, `updates.Difference*`
  и `updates.ChannelDifference*`, отдаёт декодированные события через `takeEvents()`.
- [ ] Связать `client-api` (сгенерированные типы/функции) с рантаймом `mtp`, чтобы приложение
  не писало TL-кодеки вручную.
- [ ] Живой прогон полного входа с реальным номером/кодом или бот-токеном:
  заблокирован по `PLAN.md:167-171` (нет кода/токена). Живые проверки handshake,
  `help.getConfig`, `auth.sendCode`, миграции DC и bind временного ключа прошли.

## Этап 6. Публичный интерфейс для своего клиента

- [x] `client.d`: `MtpClient` (`ClientOptions`, `connect`, `invoke`, `pump`, `takeEvents`,
  `exportState`, `close`) без файлового I/O и глобального состояния; `invoke`
  сам оборачивает запрос в `invokeWithLayer(initConnection(...))`, обрабатывает
  миграцию DC и `FLOOD_WAIT_x`; `pump` кормит `UpdateTracker` и выполняет `getDifference`.
- [x] Конфигурация приложения (`ClientConfig`, SOCKS5, `mtproxyUrl`, `SessionState`),
  выбор test/production DC через `dcId` и `config.test_mode`.
- [x] `integration.d` переведён на `MtpClient`: живой прогон через Tor подтвердил
  `connect` -> `help.getConfig` (19 dc_options) -> автоматическую миграцию
  DC 2 -> DC 1 -> `auth.sendCode` -> экспорт `SessionState` для DC 1.
  22 модуля проходят `dub test`.
- [x] Минимальный испытательный коннект через SOCKS5 готов: `TG_BOT_TOKEN` (importBotAuthorization)
  или телефон + код, `syncUpdates()` после входа, зашифрованное сохранение `SessionState`
  в `integration.d` (`TG_STATE_KEY`/`TG_STATE_FILE`, права `0600`), восстановление без DH.
  Живой прогон через Tor: первый запуск DC 2 -> миграция DC 1 -> sendCode -> сохранение
  состояния; второй запуск восстановил состояние DC 1 и выполнил sendCode без handshake.
  Fake TLS для `ee`+домен прокси не требуется по решению «только SOCKS5».

## Проверка

1. Юнит-тесты `dub test` в `mtp/` на всех этапах; новые фикстуры на фейковом прокси.
2. Живой прогон через SOCKS5/Tor и через рабочий MTProto proxy на тестовом и production DC.
3. Сверка с эталоном: layer, `initConnection`, формат obfuscated2, последовательность
   service-сообщений, количество и жизненный цикл ключей.

## Принятые решения

- Первая версия транспорта: TCP + SOCKS5 + MTProxy secret. HTTP/TLS/WebSocket (и Web/WSS-прокси)
  в первую версию не входят.
- Форматы секретов (`ee`, `dd`) сначала сверить с эталоном 7.0.5 по бинарнику и рабочим прокси,
  затем покрыть тестами только реально поддерживаемые.
- Шифрование файла `SessionState` делает клиент: `mtp` отдаёт только `serialize`/`deserialize`
  без файлового I/O, приложение шифрует ключом клиента и пишет файл с правами `0600`
  (корневой `PLAN.md` §6).
