# One pre-action correction on a private session · 首次操作前改口

This is an optional v1 extension. An existing client or server can continue without it. There is no new transport, persisted token or implied grant. See [the wire schema](freefall-protocol.v1.json), [independent lanes](parallel-windows.md) and [privacy](../docs/PRIVACY.md).

## Negotiation

- The client offers `task.steer` in `session.create.capabilities`. Only a private, single-app background session with confirmations can accept it. The Windows private window adapter accepts exactly `["ax.elements","task.steer"]` for this variant, with no images. A guide uses its own `["ax.elements","draw"]` variant. No lane can request either extension.
- Require `session.created.task_steering == true`, one directly submitted user task and the original live connection. An active `task.updated` with `task_steering == false` vetoes the feature for that task. A session-level offer alone does not qualify a compound, queued, delegated, instant, delivery or already dispatched task.
- A pending review, input or prior execution prevents a correction. Stop remains available even when the correction cannot proceed.

## Correlation and ordering

1. Block input locally. Send `computer.input.nack` in the same session with `scope = "escape"`, empty `cmd_ids` and `released`, `revision_task` equal to the previous task ID expressed as a string and `revision_id` a fresh lowercase, canonical UUID v4. Never reuse the ID.
2. The old task must stop. Only its matching `task.updated` with `state = "stopped"` and the same revision ID opens review. Silence, unrelated terminal events and stop without that echo grant nothing.
3. After explicit review, revalidate the original target. Transmit a newer observation and its matching accessibility table. A repeated sequence, pre-stop observation, missing table or different window fails the handoff.
4. Send `input.text.append` with exactly `text` and `revision_id`. Require a new, user-originated active task echoing that revision. The ID correlates this pair of transitions once. It never authorizes input. The clients bound the exchange to 75 seconds or less. The server expires it after 90 seconds and enforces its own eligibility and freshness checks.
5. Preserve the original restrictions, discard prior approval and re-plan. Allow reading or at most one separately reviewed, single-line `type #N` bound to the newly observed named field with `ax_only`. Reject submission, clicks, coordinates, shortcuts, overwrites and further steering. If uncertain, stop and ask for a complete new request. There is no rollback.

## Local checks

Run `python -B -X utf8 -m pytest -p no:cacheprovider tests/test_steering.py tests/test_protocol_spec.py tests/test_window_session.py`. The Mac client tests are in `app/Tests` under TaskSteering, SteeringSession and SteeringApp. The [Windows packaged test](../clients/windows/README.md) uses a delayed local fixture to check that only the revised action reaches review.

原任务必须先停止。只有同一会话、同一窗口、不同任务编号和新控件表均核对成功，才可确认一次修改。改口不能撤销已有操作，也不会继承授权。确认文案与批准实际填写是两个独立步骤。连接丢失、超时或焦点变化时，先检查现场，再输入完整的剩余任务。
