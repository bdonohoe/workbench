# This fork

`main` here is not a branch to build on. It's Matt's latest release with
this fork's topic branches merged in: the build to run. `fork/integrate.sh`
rebuilds it from scratch, so it's force-pushed after every rebuild.

Each topic branch in `fork/topics` is based on an upstream release tag
(`v*`), not on `main` or on another topic, so each can be offered
upstream as a pull request on its own.

## When upstream tags a release

1. `git fetch upstream --tags`
2. Merge the new tag into each topic branch, and push them.
3. `fork/integrate.sh` to rebuild `main`. Conflicts between topics that
   were resolved before are resolved again by rerere.
4. `git push --force-with-lease origin main:main`

## Rules

- Write a topic against upstream's code, not against another topic.
  Where two topics meet, the merge into `main` reconciles them.
- Merge forward into topics; don't rebase them.
- Name a topic `feat/…`, unless it's a fix that goes away once upstream
  takes it, and add it to `fork/topics` on the `fork-tools` branch.

## When upstream merges #16

[#16](https://github.com/mattbirchler/workbench/pull/16) changes the
GitHub lookup in `PullRequests.swift`, which `feat/forgejo-hosting-support`
moved to `GitHubHost.swift`. Taking the topic's side of that conflict drops
the fix, so carry it over to `GitHubHost.swift` by hand. The lookup also
has to keep asking for `baseRefName`, which `pr-base` needs.
