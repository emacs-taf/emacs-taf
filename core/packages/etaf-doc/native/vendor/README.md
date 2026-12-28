# Vendored dependencies (SHA-256 build-time fetch)

Third-party sources for `etaf-doc-typeset-native` are pinned in
`../vendor-lock.json` and materialized on demand by `../fetch-vendor.py`
when running `make -C core/packages/etaf-doc/native`.  Prebuilt user
binaries are distributed separately through `etaf-install-native`.

| Dependency | Version | Source | License | SHA-256 |
| --- | --- | --- | --- | --- |
| [Pele](https://github.com/obsidianmd/pele) | 1.13.0 | https://registry.npmjs.org/pele/-/pele-1.13.0.tgz | MIT | `00f879d86c5a6ece897ef70e18fd228a9952bba338a0cb1293b373900d7414bd` |
| [QuickJS](https://github.com/bellard/quickjs) | 2026-06-04 | https://github.com/bellard/quickjs/archive/3d5e064e9dd67c70f7962836505a7fa067bf0a4e.tar.gz | MIT | `afccd11533e21a4e49af43e6909fc7236ed0b92f25e01e1061ceb0b47e15e05d` |
| [MathJax](https://github.com/mathjax/MathJax-src) (`mathjax-full`) | 3.2.2 | https://registry.npmjs.org/mathjax-full/-/mathjax-full-3.2.2.tgz | Apache-2.0 | `d8f080d2e4bdfb75284aac34d5eff155002eca47798b1d4e4bde31453e653f87` (archive), `f17c3841d8d94521b5d4fca6e043f7e235d439bf79f1b7f76b614c8f4e4dd5e3` (`esbuild@0.25.0` bundle) |
| [mhchemParser](https://github.com/mhchem/mhchemParser) (`mhchemparser`) | 4.2.1 | https://registry.npmjs.org/mhchemparser/-/mhchemparser-4.2.1.tgz | Apache-2.0 | `2e314f7b4ace7f24786919a65ac0b9ab07d61f64d1a962625a65569eb7cacaf7` |

Retain each upstream license and copyright notice when distributing built
native modules: `pele/LICENSE`, `quickjs/LICENSE` and `mathjax/LICENSE`.
