# Product items in flight

- **MCP connector with a vault credential** (mcp-http-credential-from-the-vault). An HTTP connector reads its token from the vault at call time.
  - The operator approves exactly what will be sent, and where, before anything is read. Approval is only from the operator's own console.
  - Victor wants his first HTTP connector as soon as possible, and the avell update waits for it.
  - Stated limit, documented and not closed, by Victor's "UX first, security later": a process running as the same OS user that leaves the node's unit and gets its own terminal cannot be told apart from the operator.
  - Follow-up, after it lands: one command from "connector prepared" to "first real read" (mcp-approve-goes-on).
- **Wakes probe first and can cancel themselves** (wake-cancels-itself-and-always-probes). A due wake runs its probe before it spends a model turn, and a wake can be cancelled from its own turn.
- **Subscribe as the event wake** (subscribe-is-the-event-wake), with `within_s`. It waits for the wake fix because it changes the same files.
- **Bare calls work the first time** (bare-call-works-first-time).
- **The browser session**, Victor's top priority. It needs its own focused session.
- **The vision component** is built and waits to be switched on.

## Not doing

Calendar and contacts, OCR through packages, and bundled utilities (Victor, 02/12/2026).
