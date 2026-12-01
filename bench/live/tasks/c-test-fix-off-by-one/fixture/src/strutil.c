#include "strutil.h"

#include <string.h>

void reverse_in_place(char *s) {
    size_t n = strlen(s);
    if (n < 2) {
        return;
    }
    for (size_t i = 0; i <= n / 2; i++) {
        char tmp = s[i];
        s[i] = s[n - 1 - i];
        s[n - 1 - i] = tmp;
    }
}

int count_char(const char *s, char needle) {
    int total = 0;
    for (const char *p = s; *p != '\0'; p++) {
        if (*p == needle) {
            total++;
        }
    }
    return total;
}
