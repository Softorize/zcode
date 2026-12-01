#ifndef STRUTIL_H
#define STRUTIL_H

#include <stddef.h>

/* Reverse the NUL-terminated string in place. */
void reverse_in_place(char *s);

/* How many times `needle` occurs in `s`. */
int count_char(const char *s, char needle);

#endif /* STRUTIL_H */
