# Agent instructions

These are for agents that work on this repository. To set up a phone, follow [AGENT_SETUP.md](AGENT_SETUP.md) instead.

## Release notes

The release workflow creates each release with generated notes. Replace them with hand-written notes for people who use the modules:

1. `## Assets`: one line for each ZIP. Say when a module is new, unchanged, or has no functional changes. Don't list the JSON files.
2. Sections that concern every user, such as a changed setup recommendation, only if there are any.
3. One section for each changed module, with the version change in the heading, such as `## Privacy filter (1.9 → 1.10)`. Use the order Play Store base, Privacy filter, Provenance repair, Keybox updater. Put everything about a module in its section, and repeat a change that affects several modules in each of them.
4. The `**Full Changelog**` link.

Leave out what users don't notice or act on: build, CI, test, and documentation changes, refactoring, and other internals. Don't add a documentation section, even though some older releases have one.
