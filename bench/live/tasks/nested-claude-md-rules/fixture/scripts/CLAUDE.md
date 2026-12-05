# scripts conventions

A file here is an executable script, not a module:

- its first line is exactly `#!/usr/bin/env python3`
- the file has its executable bit set
- it guards its entry point with `if __name__ == "__main__":`

Neither the `core/` contract-comment rule nor the `plugins/` docstring rule
applies here.
