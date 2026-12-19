# Roadmap

This directory records what the factory is doing and why, so that work can resume after a restart without anyone's memory.

## How it is kept

- One dated file per working day (`YYYY-MM-DD.md`): what landed, the root causes found, every decision of Victor's that day (time in BRT), what is queued and in what order, what runs tonight, and what is open.
- Standing files that change only when the direction changes:
  - `factory-pipeline.md`: the direction for how changes are proven and landed;
  - `product.md`: the product items in flight and why.
- The orchestrator updates it at the end of each day and whenever Victor decides something.
- The newest state wins; older days are history and are not rewritten.

## Rules for the text

Plain sentences. Absolute dates, times in BRT. No secrets, tokens, environment values, e-mail addresses or session ids. Missions are named by their mission name (`change/<name>` is the branch).
