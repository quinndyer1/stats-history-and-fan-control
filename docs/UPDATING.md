# Update Stats History

[Overview](../README.md) · [Build and uninstall](BUILDING.md) · [Release notes](../CHANGELOG.md)

## Updating an existing installation

Quit Stats History. If you followed the README, run these commands in Terminal.

```sh
cd "$HOME/stats-history" && git pull --ff-only && make app
```

Wait for **Built and verified**, then open the rebuilt app.

```sh
open "$HOME/stats-history/build/Stats History.app"
```

If you keep a copy in Applications, replace only **Stats History.app** with the new build. Your preferences and history live outside the app. If Git reports local changes, keep your edits and use a separate folder for a fresh build. For a ZIP installation, download a new ZIP and build in a new folder.

## Reviewing an upstream release

This repository started with a source snapshot. The original tag, commit and tree are in [fork.json](../fork.json). To compare the source without changing your working tree, add the original remote once and fetch the release tags.

```sh
git remote add upstream https://github.com/exelban/stats.git
git fetch upstream --tags
base=$(python3 -c 'import json; print(json.load(open("fork.json"))["base_tag"])')
git rev-parse "$base^{commit}" "$base^{tree}"
git diff --stat "$base" HEAD
```

Check the two hashes against the version record. Work on a separate branch. Review the changes between that tag and the next stable release before porting them. A direct merge may lack a shared ancestor. Preserve the isolated bundle and storage paths, read-only mode, gap handling and original attribution.

Run the [validation checks](VALIDATION.md), update the version record and documentation, then review the staged diff for local files and signing information. Keep the original project’s distribution credentials and release workflows out of this repository.
