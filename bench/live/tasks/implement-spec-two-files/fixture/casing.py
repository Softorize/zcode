"""Identifier casing helpers."""


def to_snake_case(name):
    """Convert a CamelCase or mixedCase identifier to snake_case.

    Rules, in order:

    1. A boundary is inserted before every uppercase letter that follows a
       lowercase letter or a digit.
    2. A boundary is inserted before the last uppercase letter of a run of
       uppercase letters when that run is followed by a lowercase letter.
    3. Every boundary becomes a single underscore, and the whole result is
       lowercased.
    4. Characters that are already underscores are kept as single
       underscores; no run of two or more underscores ever appears in the
       output, and the result never starts or ends with an underscore.

    Examples:

        to_snake_case("CamelCase")      == "camel_case"
        to_snake_case("mixedCase")      == "mixed_case"
        to_snake_case("HTTPServer")     == "http_server"
        to_snake_case("parseHTTPCode")  == "parse_http_code"
        to_snake_case("already_snake")  == "already_snake"
        to_snake_case("Value2Text")     == "value2_text"
        to_snake_case("A")              == "a"
        to_snake_case("__Weird__Name_") == "weird_name"
    """
    raise NotImplementedError("to_snake_case is not implemented yet")
