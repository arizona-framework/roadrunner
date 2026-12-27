# Governance

Roadrunner is maintained by one person, [@williamthome](https://github.com/williamthome). This page says how decisions are made, so contributors and users know what to expect.

## Decisions

The maintainer decides what goes into Roadrunner. Ideas and bugs are discussed in [issues](https://github.com/arizona-framework/roadrunner/issues), changes in pull requests, and when one is refused, the reason is written there.

What counts, in this order: security, following the HTTP standards, reliability, speed, new features.

## Changes

Changes to `main` come in through pull requests, the maintainer's too. They are tested on every supported Erlang/OTP version, with full line coverage, static analysis and the protocol suites. The maintainer can merge before the checks on GitHub are done, for an urgent security fix for instance, when the change was tested in full before. See [CONTRIBUTING.md](CONTRIBUTING.md) for how to send one.

## Releases

The maintainer publishes the releases, on GitHub and on [Hex](https://hex.pm/packages/roadrunner). The release notes name what changes for users and how to upgrade. Security fixes go to the latest stable version too, where they apply.

## Security

Problems are reported and fixed in private first, as [SECURITY.md](SECURITY.md) describes. Once a fix is released, an advisory is published.

## Becoming a maintainer

Contributors who send good changes over some time, help in issues and reviews, and share the priorities above can be invited by the maintainer to become one. With more than one maintainer, decisions are made by agreement, and the first maintainer decides if there is none.

## Changes to this page

They come in through a pull request, as everything else.
