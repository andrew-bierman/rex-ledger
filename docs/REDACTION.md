# Redaction coverage

Redaction is best effort. It is regex based and misses secrets in shapes it does not know. The hook (`hooks/ledger.sh`) redacts command lines before they are written. The recorder (`lua/rex_ledger/redact.lua`) redacts output snippets before they are stored. Both match case-insensitively.

Treat the data directory like your shell history.

## Covered

| Shape | Command lines | Snippets | Exercised by a test |
| --- | --- | --- | --- |
| `NAME=value` where the name mentions secret, token, password, passwd, passphrase, api key, private key, access key, credential or `_key` | yes | yes | `SECRET_TOKEN=` in `tests/hook.sh` |
| `NAME: value` and `NAME = value` with the same names | yes | yes | yes |
| `--password x`, `--token x`, `--api-key=x` style flags | yes | yes | `--password`, `--api-key` |
| `Authorization:` headers and `Bearer` tokens | yes | yes | yes |
| Prefixes `ghp_`, `gho_`, `ghu_`, `ghs_`, `ghr_`, `sk-`, `AKIA` | yes | yes | `ghp_`, `gho_`, `ghu_`, `ghs_`, `ghr_`, `AKIA` |
| Prefixes `github_pat_`, `glpat-`, `xox[abprs]-`, JWT `eyJ` | yes | yes | `github_pat_`, `glpat-`, `xoxa-`, `xoxb-`, `xoxp-`, `xoxr-`, `xoxs-`, `eyJ` |
| Prefixes `npm_`, `sk_live_`, `sk_test_`, `rk_live_`, `hf_`, `AIza` | yes | yes | `npm_`, `sk_live_`, `sk_test_`, `rk_live_`, `hf_`, `AIza` |
| `user:password@` in URLs | yes | yes | yes |
| `mysql -pPASSWORD` (also mysqldump, mysqladmin, mariadb) | yes | yes | yes |
| `sshpass -p PASSWORD` | yes | yes | snippets only |
| `docker login -p PASSWORD` (also podman, buildah, nerdctl) | yes | yes | yes |
| `curl -u user:pass` (also `-u :pass`, `-sSu`), `--user`, `--proxy-user` | yes | yes | yes |
| Private key blocks, also with one end cut off | yes | yes | yes |
| JSON `"password": "..."` | yes | yes | yes |

"Exercised by a test" means `tests/hook.sh`, `tests/unit.lua` or `tests/verify.lua` feeds that shape in and checks it is gone. Rows marked **no** are written from the code, not verified.

## Not covered

A secret in any other shape is stored as typed: a bare password argument, a value starting with a dash (`--password -x`), a value printed by `cat`, a secret split across lines.

## Adding patterns

- Command lines: `REX_LEDGER_REDACT_EXTRA`, ERE patterns, one per line. An optional first group is kept.
- Snippets: `redact_patterns` in the recorder's environment (`REX_LEDGER_REDACT_PATTERNS`), Lua patterns, one per line.
- Skip recording entirely with `REX_LEDGER_IGNORE_CMDS`, `REX_LEDGER_IGNORE_DIRS` or `snippets = false`.
