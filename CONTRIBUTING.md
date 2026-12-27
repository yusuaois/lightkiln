# Contributing

Thank you for helping with Lightkiln.

## Report a problem

Open an [issue](https://github.com/yusuaois/lightkiln/issues). Describe what you did, what you expected, and what happened.
Add the version of the app, your system, and the format of the photo. **Report a Problem** in the settings collects this
information and a log for you. Read the text before you send it, because issues are public.

## Change the code

For a larger change, open an issue first, so that you don't work on something that is already being done or that doesn't
fit.

1. Read [docs/architecture.md](docs/architecture.md) and [docs/development.md](docs/development.md), and then the page
   in [docs](docs/README.md) for the part you want to change.
1. Create a branch and make the change. Keep it to one subject.
1. Add a test. For a bug, the test must fail without your fix.
1. Run `fvm flutter analyze` and `fvm flutter test`.
1. Open a pull request. Say what changes for the user, and on which systems you tried it. Windows and Android matter
   most.

## Commit messages

Use [Conventional Commits](https://www.conventionalcommits.org): type, scope, and a short description.

```text
fix(retouch): keep the source point when the photo is rotated
```
