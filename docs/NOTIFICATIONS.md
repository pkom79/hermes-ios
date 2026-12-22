# iPhone notifications

Hermes runs on the Mac and sends the alert through Apple's push service (APNs). The iPhone needs no open connection and no running app. Tapping an alert opens the exact server, agent and chat. Fetching that chat still needs the route to the server (Tailscale, for a private one).

## What sends an alert

| Alert | Sent when |
| --- | --- |
| Approval needed | An agent waits for permission to run something |
| Question | An agent waits for an answer |
| Reply ready | A message sent from this phone, or a routine that reports to a chat, finished |
| Couldn't finish | That same work ended with an error |
| Hermes restarted | That same work was lost in a restart or crash |

- A question is also withdrawn or replaced when it is answered elsewhere, runs out of time, or its work ends.
- No alert: tool steps, subagents, one-shot jobs, a reply stopped by the user, or a reply in the chat already on screen.
- Approvals and questions reach every phone that turned alerts on. A phone that didn't start the work hears 20 seconds later.
- Reply alerts go only to the phone that is waiting for the reply. The app announces each submission with `PUT /expected` and withdraws it when the message is cancelled, edited or rejected.
- Routine results can be turned off per phone (**Notifications → Routine results**).
- An update that an agent files in its own chat without a turn (the notice-view plugin calls `notify_update`) alerts once and follows the same choice.

## Approve or deny from the alert

Approval alerts have **Approve once** and **Deny**. Approve once needs Face ID or the passcode. "Always allow" is never offered there.

`ApprovalResponder` opens its own short connection, asks Hermes for the pending request again and answers only when the request ID **and** the exact command still match what the alert showed. If the request is gone, expired, changed or already answered, nothing is approved and a local notification says what happened. A command longer than 400 characters or 8 lines, or one with invisible characters, isn't shown in an alert. Such a request has no buttons and opens the app instead.

## What Apple and the Lock Screen can read

- The alert's text is encrypted for one phone and one connection (AES-256-GCM, AAD = event ID). `HermesIOSNotificationService` decrypts it on the phone. If it can't, the phone shows a general sentence such as "An agent needs your approval."
- Apple sees opaque identifiers: event, saved connection, agent profile ID, chat ID and request ID. It never sees names, text, commands, server addresses or credentials.
- **Show previews** is off by default. The Lock Screen then names the agent, plus the command for an approval. With it on, alerts also show the chat's title and the start of the reply.
- Live Activity updates can't be encrypted. They carry the agent's name and a fixed label ("Running a command"), never text from the chat.
- The key is random, renewed at each registration, kept in the shared Keychain group, and sent only over HTTPS, localhost or Tailscale.

## Requirements

1. An explicit Apple App ID with **Push Notifications**, and a provisioning profile that contains `aps-environment`.
2. An APNs signing key from the same Apple team, for the right environment. Development-signed apps use the sandbox, even in Release.
3. The plugin installed and enabled in the root Hermes profile **and in every agent profile** that should send alerts.
4. **Settings → Notifications** in the app, turned on for the server.

**Send a test alert** on that screen goes through Apple and back. The screen also says when the server isn't set up, when Apple refused the key, and when the sender stopped.

## Server setup

Copy `server/hermes-ios-push` into `plugins/` of the Hermes root and of each `profiles/<agent>`, and add `hermes-ios-push` to `plugins.enabled` in each `config.yaml` without replacing what is there. Restart Hermes when no agent is working. The Python environment needs `requirements.txt` (Hermes 1.0.8 already has all of it).

Settings live in `<Hermes root>/ios-push/apns.json` (folder mode 700). Keep the key in a password manager:

```json
{
  "topic": "com.example.app",
  "vault": {
    "command": "/Applications/The Vault.app/Contents/MacOS/VaultConnector",
    "credential": "<credential ID>",
    "key_id": "<field with the key ID>",
    "team_id": "<field with the team ID>",
    "key": "<field with the .p8 text>"
  }
}
```

The plugin then starts `push_sender.py` through that command. Only this child process ever holds the key, in memory. It stops when Hermes stops and is restarted with increasing delays if it fails (`ios-push/sender.log`). Without a password manager, use `"team_id"`, `"key_id"` and `"key_path"` (absolute path of a private `.p8` file) instead of `"vault"`.

Other settings: `topic` (the app's bundle ID, default `org.hermesios.HermesIOS`), `widgets_refresh_minutes` (default 60, 0 turns it off), `agent_tool` (default false, see below). `HERMES_IOS_PUSH_HOME` moves the folder and must then be the same for every Hermes process.

## How it works

- Hooks: `pre_llm_call`, `pre_tool_call`, `post_llm_call`, `on_session_end`, `on_session_prompt`, `on_session_prompt_settled`. They only observe, and run on one background thread so a slow disk can't slow an agent down. The plugin never submits, resumes or stops anything.
- Routes: `/api/plugins/hermes-ios-push/` (`status`, `devices`, `expected`, `presence`, `activities`, `test`), behind the normal sign-in. Refusals never repeat what was sent.
- Storage: `notifications.sqlite` (mode 600, `secure_delete`). Encrypted text leaves the outbox as soon as an alert is sent, dropped or withdrawn. Alerts expire after 24 hours, approvals when the request does.
- Turns are recorded with the process that runs them (ID and start time). After a restart, turns whose process is gone are reported as "Hermes restarted". A reply the user stopped is told apart from a shutdown by Hermes' own exit reason.
- Presence: while a chat is on screen the app sends `PUT /presence` every 45 seconds (75 second lifetime). Presence drops reply alerts and only delays questions.
- Delivery is best effort. Temporary failures are retried with increasing delays. Focus modes and iOS settings still apply. Apple's 410 or `BadDeviceToken` removes that phone.

### `ios_notify`

Agents can get a tool that sends one short alert (`"agent_tool": true`). It is off by default. The title is always the agent's name, the limits are 5 per hour and 20 per day per agent, and it refuses to run for `api_server`, which reads untrusted content.

## Checks

```sh
python scripts/test_push_service.py     # storage, encryption, timing, withdrawal, restarts, privacy, routes, APNs over a stand-in
python scripts/test_ios_notify.py       # the agent tool
scripts/gateway_fixture/fixture.sh start
python scripts/gateway_fixture/check_push.py "$HERMES_FIXTURE_DIR"     # the plugin in a real Hermes, including a crash
```

Run them with Hermes' own Python. None can reach Apple: the fixture's sandbox allows only connections to the same Mac. `scripts/check_ios_notify_contract.py` needs the older 0.21.7 fixture (`scripts/integration_server.py --push-plugin`).

`HermesIOSTests/Fixtures/notification-vector.json` is the encryption vector shared by the Swift and Python tests. `simctl push` doesn't run a notification service extension, so decryption on arrival and the alert's buttons need a signed build and a real push.

References: [remote notification server](https://developer.apple.com/documentation/usernotifications/setting-up-a-remote-notification-server), [APNs registration](https://developer.apple.com/documentation/usernotifications/registering-your-app-with-apns), [Hermes hooks](https://hermes-agent.nousresearch.com/docs/user-guide/features/hooks#plugin-hooks).
