# Contributing

Thanks for your interest in contributing to a printemps-tokyo project.

## Development

1. Fork / clone the repository
2. Install [Zig](https://ziglang.org/) 0.16.0
3. Create a branch: `git switch -c feat/your-change`
4. Make your change and verify locally:
   ```bash
   zig fmt --check .
   zig build
   zig build test
   ```
5. Commit and open a pull request

## Commit messages

[Conventional Commits](https://www.conventionalcommits.org/) are preferred
(`feat:`, `fix:`, `docs:`, `chore:`, `refactor:`, `test:`).

## Pull requests

- Keep one PR focused on a single purpose
- CI (fmt / build / test) must be green
- Update the README and tests when behavior changes
- New format annotators must never trust length fields: every read is bounded
  by the input size and malformed input must yield an `invalid` span, not a
  crash

## Bug reports and requests

Please open an [issue](../../issues) using the templates.
