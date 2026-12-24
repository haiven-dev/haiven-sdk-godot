# Contributing

Contributions are welcome. This repository is public. Bug reports, fixes,
and documentation improvements are all useful. Contributions are accepted
under the Apache License, Version 2.0. See [LICENSE](LICENSE).

## Issues

Open a GitHub issue for a bug, a question about behavior, or a change you
want to discuss before writing it. Search open issues first.

Include the addon version, the Godot version, and the steps that show the
problem. Do not paste access tokens, passwords, or private endpoints.

## Pull requests

1. Fork the repository and branch from `main`.
2. Keep the change focused.
3. Use a [Conventional Commits](https://www.conventionalcommits.org/)
   subject:

   `type(scope): subject`

   `type` is one of `feat`, `fix`, `docs`, `deps`, `style`, `refactor`,
   `perf`, `test`, `build`, `ci`, `chore`, or `revert`. `scope` is
   optional.
4. Open the pull request against `main`. Say what changed and how you
   checked it.

Do not commit access tokens, passwords, private endpoints, or local
credentials.

## After your pull request merges

A maintainer squash-merges an approved pull request into one commit. You stay
its author, and anyone else who wrote a commit in it is credited as a
co-author. This repository is published from Haiven's source, so the
maintainer then carries your change into that source with the same authorship;
otherwise the next publish would undo it. Your merged pull request is then
listed in [CONTRIBUTORS.md](CONTRIBUTORS.md).

## Checks

Godot 4.5.1 stable is the version this repository is written for. From the
repository root, import the project once, then run each headless test script:

```sh
godot --headless --path . --import
godot --headless --path . --script protocol_test.gd
godot --headless --path . --script session_test.gd
```

The same command runs every other `*_test.gd` script at the repository root
except `conformance_test.gd`, `client_conformance_test.gd`,
`http_transport_test.gd` and `motd_presentation_test.gd`, which need input this
repository does not hold. The other scripts keep their fixtures in this tree.
Each must print its `HAIVEN_TEST_PASS` line, and any script error fails the
run.

`Haiven.Godot.csproj` references the public `haiven-sdk-unity` core.
That checkout is not required for these checks.
