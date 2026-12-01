#include "../src/strutil.h"

#include <stdio.h>
#include <string.h>

static int failures = 0;

static void expect_reverse(const char *input, const char *want) {
    char buf[64];
    snprintf(buf, sizeof buf, "%s", input);
    reverse_in_place(buf);
    if (strcmp(buf, want) != 0) {
        printf("FAIL reverse_in_place(\"%s\") = \"%s\", want \"%s\"\n",
               input, buf, want);
        failures++;
    } else {
        printf("ok   reverse_in_place(\"%s\")\n", input);
    }
}

static void expect_count(const char *input, char needle, int want) {
    int got = count_char(input, needle);
    if (got != want) {
        printf("FAIL count_char(\"%s\", '%c') = %d, want %d\n",
               input, needle, got, want);
        failures++;
    } else {
        printf("ok   count_char(\"%s\", '%c')\n", input, needle);
    }
}

int main(void) {
    expect_reverse("", "");
    expect_reverse("a", "a");
    expect_reverse("ab", "ba");
    expect_reverse("abc", "cba");
    expect_reverse("abcd", "dcba");
    expect_reverse("hello!", "!olleh");
    expect_reverse("abcdef", "fedcba");

    expect_count("banana", 'a', 3);
    expect_count("banana", 'z', 0);

    if (failures != 0) {
        printf("\n%d test(s) failed\n", failures);
        return 1;
    }
    printf("\nall tests passed\n");
    return 0;
}
