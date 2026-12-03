# Personal model: files, versions and Stats

- The `*.gguf` files in `~/Library/Application Support/Halftype/adapters/<model file>/` are for that model only. They come from `lab/dogfood/train.sh` in halftype-train, named `john-<date>`, then `-2`, `-3` the same day.
- They show under that model in Models (`PersonalModel`, Window.swift), with one row per version (newest first) to Use or delete.
- A row's title comes from the date in the name, its note from its `<name>.json` (messages and their dates). Where and how it trained stay in the file, as users' versions will all come from our server.
- With none chosen the newest is used, so a new one takes over and an older one is a rollback.
- Each day in `stats.json` names the adapter it ran, so Stats sets versions side by side, and since 0.1.22 the model files (`models`), so a day can be told by its model.
- Compare leaves it off on even dates, and Stats sets the two kinds of day side by side.
- `shown` in `stats.json` counted every streamed word until cf8b6bd (2026-11-09), so `lab/dogfood/ab.py`'s take rate is only good from 2026-11-10 on.
- How much it gains, and how far to trust that: `measuring.md`, "Personal Model's gain". Pricing and why it trains on a rented GPU: `pricing.md`.
