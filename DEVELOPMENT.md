# Reprise development

## Building

Xcode Command Line Tools and an Apple Silicon Mac are required:

```sh
git clone https://github.com/reelgroove-labs/reprise.git
cd reprise
./install.sh
```

`install.sh` builds the app, places it in `/Applications/Reprise.app`, embeds Sparkle,
signs it and (re)starts it. The first build needs internet access to fetch Sparkle.

### Keeping Full Disk Access after a rebuild

An ad-hoc signature changes with every build, so macOS forgets Full Disk Access.
`install.sh` therefore uses the local certificate **Encore Local Signing** if it exists.
Create it once:

```sh
WORKDIR=$(mktemp -d)
openssl req -x509 -newkey rsa:2048 -keyout "$WORKDIR/encore.key" -out "$WORKDIR/encore.crt" \
  -days 7300 -nodes -subj "/CN=Encore Local Signing" \
  -addext "keyUsage=critical,digitalSignature" \
  -addext "extendedKeyUsage=critical,codeSigning" \
  -addext "basicConstraints=critical,CA:false"
openssl pkcs12 -export -out "$WORKDIR/encore.p12" \
  -inkey "$WORKDIR/encore.key" -in "$WORKDIR/encore.crt" -passout pass:encorebuild
security import "$WORKDIR/encore.p12" -k "$HOME/Library/Keychains/login.keychain-db" \
  -P encorebuild -T /usr/bin/codesign -A
rm -rf "$WORKDIR"
```

Choose *Always Allow* the first time `codesign` asks.

## Releasing a new version

```sh
scripts/release.sh --dry-run 1.6.76 "Release notes"   # every check, publishes nothing
scripts/release.sh 1.6.76 "Release notes"             # real release
```

The script first checks that everything is ready and that no recording is running. Then
it builds the app, creates and signs the zip, creates the GitHub release and only after
that updates `appcast.xml`, so existing installs never see the update before the file is
there.
