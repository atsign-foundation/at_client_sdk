## 0.1.0

- Browser bridge `create` opens an `at_client` session from a keys file, returning once PKAM has succeeded, and rejections are `{code, message}` objects with codes listed in `docs/projects/wasm/js-api.md` section 6.2.
- `bridge-manifest.json` publishes the bridge surface and error codes, and `tool/build.sh` builds `dart2js` or `dart2wasm` (proposed decision D-38, pending review).
- Bridge releases are tagged `at_client_web-bridge-<version>`, with `wasm-` before the version for dart2wasm, and a second release of a version for the same target fails.
