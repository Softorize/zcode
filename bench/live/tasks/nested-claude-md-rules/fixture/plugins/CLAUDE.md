# plugins conventions

The opposite of `core/`. Functions here carry a **one-line docstring** and no
contract comment:

- the docstring is a single line
- it begins with `Returns `
- it ends with a period
- a `# contract:` comment anywhere in this directory is a mistake

Every public name in this directory is also listed in `plugins/__init__.py`'s
`__all__`, in alphabetical order.
