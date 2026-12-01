# SPDX-License-Identifier: MIT

def shout(text):
  """Return the text in upper case with an exclamation mark."""
  if not text:
    return "!"
  return text.upper() + "!"


def initials(name):
  """Return the dotted initials of a space-separated name."""
  parts = [one for one in name.split(" ") if one]
  return ".".join(part[0].upper() for part in parts)
