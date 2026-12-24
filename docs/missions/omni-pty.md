# Omni terminal PTY — compare completed turns

Both factory failures of term-remote-pty on ee565a6c6732 show a spinner in one frame and session totals in the other. The sides swap on retry. Reproduce with a delayed stream end. Require the last answer, finished turn and updated totals in the same pane before checking frame stability. Preserve comparison, deadlines, real program and provider assertions. No product or desktop changes. Verify ordinary and deliberately delayed completion on real private tmux PTYs, then use the factory.
