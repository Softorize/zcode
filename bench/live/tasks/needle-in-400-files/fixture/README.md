# eventbus

`handlers/` holds four hundred handler modules, twenty to a group, named
`gNN/hNN.py`. Nothing about a module's name says which event it handles: the
event name is inside the file, in its `EVENT` constant.

`docs/status.md` is the table of which status code each class of outcome gets.
