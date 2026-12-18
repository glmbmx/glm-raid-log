# GLM Raid Log Platform

Central dungeon/raid performance and loot records for GLM (WoW Forever).

## How it works
1. Install the addon in `tools/GLMLogButton` into
   `World of Warcraft\_forever_\Interface\AddOns\`.
   LOG button toggles combat logging (auto mode starts in instances),
   LOOT button toggles loot recording.
2. Run `tools/companion/GLM-AutoUploader.ps1` in the background.
   Copy `glm-uploader.config.example.json` to `glm-uploader.config.json`
   and set your account name and paths. When logging stops, it pushes
   the run into `data/inbox/<accountName>/<fingerprint>/` automatically.
3. Each raider uploads under their own GitHub account (collaborator
   access required). No shared credential is embedded anywhere.
4. Same run uploaded by several raiders shares one fingerprint; the
   site merges them into a single canonical run and unions loot entries.
5. Optional: set `discordWebhookUrl` in your local config to announce
   uploads to the GLM Discord. Never commit a real webhook URL.

## Site
GitHub Pages serves `index.html`, which reads run and loot data from
this repository via the GitHub API.
