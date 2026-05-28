# claude-portfolio-marketplace

Personal Claude Code plugin marketplace for the `playerjohnson` portfolio.

## Add the marketplace

```
/plugin marketplace add playerjohnson/claude-portfolio-marketplace
```

## Plugins

| Plugin | Install | Purpose |
|---|---|---|
| [`portfolio-safety`](plugins/portfolio-safety) | `/plugin install portfolio-safety@playerjohnson-portfolio` | block-secrets, rls-required, verify-working-tree hooks |

## Structure

```
.claude-plugin/marketplace.json     catalog
plugins/portfolio-safety/
  .claude-plugin/plugin.json        manifest
  hooks/hooks.json                  hook wiring (uses ${CLAUDE_PLUGIN_ROOT})
  hooks/*.sh                        the three hook scripts
  README.md
```

## Validate

```
claude plugin validate .                              # marketplace.json
claude plugin validate ./plugins/portfolio-safety     # plugin + hooks
```
