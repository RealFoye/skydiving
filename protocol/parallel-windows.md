# Parallel windows in v1 · 并行窗口

分窗协议只用于用户在本机核对过的独立后台窗口。每路一个连接、一条任务和一张随观察更新的控件表。旧版单路会话不带分窗字段。分组或窗口标识仅用于本次绑定，不是身份认证凭据，也不交给模型。窗口所有权始终由原生端复核。

## Connection and ownership

Each authorized background window uses its own `/v1/session` connection. This is a strict subset of v1. No new event types are required. Old clients omit all new fields. A client requesting parallel control must refuse to continue if the server does not echo the exact routing data.

* The native picker assigns one lowercase v4 UUID `lane_group` per launch, an opaque ASCII `lane_window` tied to process birth and window ID, and one slot per connection. The `lane_id` values `1`, `2`, `3` use colors `#245AD3`, `#047568`, `#8544B8` respectively. `lane_label` is the app name, equal to `target_app`, at most 80 printable characters. Do not send the window title as a label.
* `session.create` includes those five fields. Only `background` is negotiated, with `capture=app`, `capabilities=["ax.elements"]`, no displays, no app notes or drive consent, and confirmations enabled. The native backend is `ax` on macOS or `uia` on Windows.
* The hub permits a single group of at most three distinct slots and windows per platform at a time. An active conventional input session, held input or outstanding acknowledgement prevents a new reservation. Conflicting commands fail instead of waiting on old observations. A connection closes before its reservation is released. A host with separate worker processes must enforce exclusivity in the parent as well.
* Every message after creation is bound to the connection's session ID. The server includes exactly the presentation fields `lane_id`, `lane_color`, `lane_label` at the top level of the data for `session.created`, `computer.commands`, `task.updated`, `confirm.request` and `ink.draw`. A mismatch ends the lane. No command-level routing fields are accepted. Never use a server-supplied window ID to select a new target.

## Observation and execution

Publish a verified `ax.elements` table before the single `input.text.append` (1–1800 characters). Only controls in the chosen window are eligible. Exclude secure controls and field values. Numbers are one-based, contiguous and local. A new frame increases `frame_seq`. Unchanged tables keep their ID, changed tables use a fresh ID. No binary media is accepted.

Only `press #N`, `type #N "…"`, `point #N` and non-input `wait`, `say`, `note`, `done` are eligible. Clients can restrict this further. Each batch contains one command with `mode=background`, matching `seq` and `frame_seq`, and no target coordinates or images. Element commands include `ax_only=true` and an exact local table and index. The native client rereads the same control, checks authorization and reports a receipt. A server approval never waives a local check. Verification failure or uncertain delivery must not cause a replay. A pointer indicator never drives a system input device.

A pause sends `client.state` with `lane_paused=true`, empty `held` and a dummy `pointer` at (0,0). Publish a fresh observation before sending the corresponding false state. No new confirmation or action may be dispatched while paused. Approval timers keep running. Stop revokes native permission immediately, then attempts a negative acknowledgement and closes that connection. Group stop invalidates all local permissions first. Already submitted operating system calls cannot be undone.
