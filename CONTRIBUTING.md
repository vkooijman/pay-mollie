# Contributing to pay-mollie

Thanks for helping! Bug reports, documentation fixes and pull requests are all welcome.

## Reporting a bug

Open an issue with the versions of pay-mollie, Pay, mollie-api-ruby, Rails and Ruby, what you did,
what you expected and what happened. Include the Mollie object ids (`tr_…`, `sub_…`, `mdt_…`) and
statuses involved. **Never paste API keys, webhook tokens or customer data.**

Report security problems privately: see [SECURITY.md](SECURITY.md).

## Before a bigger change

Open an issue first to discuss features or changes to behaviour. pay-mollie follows Pay's API: a
new feature should work the way Pay's other processors (Stripe in particular) do. Where Mollie
can't do that, document how pay-mollie emulates it or raise `Pay::NotSupportedError`.

## Development

```sh
bundle install
bin/rails db:schema:load RAILS_ENV=test   # once
bundle exec rake                          # standard (lint) + tests
```

- Tests use Minitest with the dummy app in `test/dummy`, WebMock for unit tests, and VCR cassettes
  recorded against Mollie **test mode** where real responses matter.
- Style is [standard](https://github.com/standardrb/standard); `bundle exec standardrb --fix`
  fixes most offenses.
- Every public method has YARD docs. Anything apps shouldn't call is `private` or `@api private`.
  Preview the docs with `bundle exec yard server --reload`.
- Inside `module Pay::Mollie`, write `::Mollie::…` for mollie-api-ruby's classes.
- Every call to Mollie goes through mollie-api-ruby; wrap its errors in `Pay::Mollie::Error`.
- Webhook handlers must be safe to run twice: Mollie can deliver a webhook more than once.

[docs/development.md](docs/development.md) explains how pay-mollie plugs into Pay, how to record
cassettes, and how to try your change by hand against Mollie test mode with the dummy app.

## Commit messages

Commits follow [Conventional Commits 1.0.0](https://www.conventionalcommits.org/en/v1.0.0/):

```
<type>[optional scope][!]: <description>

[optional body]

[optional footer(s)]
```

- **Type**: `feat`, `fix`, `docs`, `test`, `refactor`, `perf`, `style`, `build` (dependencies,
  gemspec), `ci`, `chore` (tooling, the demo app) or `revert`.
- **Scope** (optional): the area in parentheses, lowercase, for example `checkout`, `webhooks`,
  `subscriptions`, `refunds` or `demo`.
- **Description**: imperative mood, lowercase start, no full stop, the first line at most 72
  characters. For example: `fix(refunds): refund what Mollie has left, not what the local record says`.
- **Body** (optional): what changed and why, wrapped at 72 characters.
- **Breaking changes**: `!` before the colon plus a `BREAKING CHANGE:` footer that explains how to
  migrate.

Keep each commit to one logical change.

## Pull requests

- Add tests for the change, and update the README or `docs/` when behaviour changes.
- Add a line to `CHANGELOG.md` under "Unreleased".
- Keep CI green: `bundle exec rake` runs what CI runs.

By contributing, you agree that your contributions are licensed under the [MIT License](LICENSE),
and you agree to follow the [code of conduct](CODE_OF_CONDUCT.md).
