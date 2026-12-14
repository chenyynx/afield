# Contributing

Thank you for contributing to Afield.

## Setup

Each component installs and validates independently:

```bash
# Connector (Node >= 22.5)
cd connector-v3
corepack yarn install
corepack yarn check

# Control plane (Python 3.12)
cd server-v3
uv sync
uv run ruff check afield_control tests
uv run pytest -q   # requires AFIELD_CONTROL_TEST_DB_URL and AFIELD_CONTROL_TEST_REDIS_URL

# Web (internal workbench)
cd web-v3
corepack yarn install
corepack yarn test && corepack yarn typecheck && corepack yarn contracts:check

# iOS core package
cd ios-v3/Packages/AfieldClientCore
swift test
```

iOS App builds with Xcode (`ios-v3/Afield.xcodeproj`).

## Commits

- Use [Conventional Commits](https://www.conventionalcommits.org/): `<type>(<scope>): <imperative summary>`.
- Allowed types: `feat`, `fix`, `perf`, `refactor`, `docs`, `test`, `build`, `ci`, `chore`, `revert`.
- Allowed scopes: `ios`, `server`, `connector`, `web`, `protocol`, `cloud`, `docs`, `repo`, `deps`.
- Keep the summary imperative and without a trailing period. Explain **why** in the body (required for non-`docs` commits).
- Reference the related plan item with `Refs:` in the footer when applicable.
- One logical change per commit; do not rewrite pushed history or force push.

## Branches and Pull Requests

- Branch from `main`: `feat/<topic>`, `fix/<topic>`, or `chore/<topic>`.
- `main` is protected: open a pull request, keep it focused, and merge with squash.
- Before requesting review, run the checks relevant to the components you touched and fill in the PR template.
- If you change a service or API signature, regenerate contracts and commit the generated clients with the change.
- Lockfiles (`yarn.lock`, `uv.lock`, `Package.resolved`) are committed. Do not remove them from git.

## Code and UI Rules

- UI components are frozen: change the data layer rather than rewriting views unless the change is one of the approved categories.
- Never hard-code agent-specific behavior in shared code; use capabilities, selections, and descriptors.
- Keep internal naming consistent (see `AGENTS.md`); the protocol name `AAP` stays as the Afield Agent Protocol.
- Do not commit secrets, certificates, `.env` files, or build artifacts.

## License

By contributing, you agree that your contributions are made under the repository's proprietary license terms (`LICENSE`). Third-party components remain under their respective licenses (`THIRD_PARTY_NOTICES.md`).
