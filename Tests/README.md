# Last.fm checks on macOS

From the repository root with Xcode selected, run the hostless tests and the loopback integration fixture.

```sh
xcodebuild -project PlayStatus.xcodeproj -scheme LastFMTests -destination 'platform=macOS' CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= test
python3 Tests/ProxyFixture/proxy_fixture.py
```

The XCTest target exercises the API response handling, queue and settings with isolated preferences, temporary queue files and a disposable Keychain service. It uses generated credentials.

The Python fixture compiles the app’s Swift networking code, runs local HTTPS, SOCKS5 and HTTP CONNECT servers, and registers a temporary machine-local Bonjour hostname. A direct HTTPS control and a session-level alternate proxy make bypass observable. The test client trusts its generated certificate only for the fixture. A fresh process restores the saved route and submits a fixture play to the local origin.
