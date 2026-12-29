# PlayStatus Homebrew Tap

This is the official Homebrew Cask tap for PlayStatus.

Install the current release with:

```sh
brew install --cask nbolar/playstatus/playstatus
```

PlayStatus updates itself through Sparkle. To have Homebrew explicitly replace
an auto-updating cask, run:

```sh
brew upgrade --cask --greedy playstatus
```

Homebrew 6 and later only loads third-party casks you have trusted. The install
command above trusts PlayStatus for you. If Homebrew still reports it as
untrusted, for example when upgrading a copy you installed with an older
Homebrew, run this once and try again:

```sh
brew trust --cask nbolar/playstatus/playstatus
```
