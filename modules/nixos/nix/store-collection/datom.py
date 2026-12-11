"""Datom text, read and written by position (vision:datom-syntax:0).

Only what the registry's requests and the collector's ledger hold: strings,
integers, decimals, variants, structs and vectors.
"""

DELIMITERS = frozenset("{}[]«»;")


class Unreadable(Exception):
    """The text is not the datom its position asks for."""


class Reader:
    def __init__(self, text):
        self.text = text
        self.at = 0

    def blank(self):
        while self.at < len(self.text):
            glyph = self.text[self.at]
            if glyph.isspace():
                self.at += 1
            elif glyph == ";":
                end = self.text.find("\n", self.at)
                self.at = len(self.text) if end < 0 else end
            else:
                return

    def finished(self):
        self.blank()
        return self.at == len(self.text)

    def expect(self, glyph):
        self.blank()
        if not self.text.startswith(glyph, self.at):
            raise Unreadable(self.text[self.at:])
        self.at += 1

    def closes(self, glyph):
        self.blank()
        if self.text.startswith(glyph, self.at):
            self.at += 1
            return True
        return False

    def head(self):
        """A variant's head, and whether a payload is glued to it."""
        self.blank()
        start = self.at
        while self.at < len(self.text) and self.text[self.at].isalnum():
            self.at += 1
        name = self.text[start:self.at]
        if not name or not name[0].isupper():
            raise Unreadable(self.text[start:])
        if self.text.startswith(".", self.at):
            self.at += 1
            return name, True
        return name, False

    def string(self):
        self.blank()
        if self.text.startswith("«", self.at):
            return self.quoted()
        start = self.at
        while self.at < len(self.text):
            glyph = self.text[self.at]
            if glyph.isspace() or glyph in DELIMITERS:
                break
            self.at += 1
        if self.at == start:
            raise Unreadable(self.text[start:])
        return self.text[start:self.at]

    def quoted(self):
        self.at += 1
        depth = 1
        pieces = []
        while self.at < len(self.text):
            glyph = self.text[self.at]
            if glyph == "\\" and self.text[self.at + 1:self.at + 2] in ("«", "»"):
                pieces.append(self.text[self.at + 1])
                self.at += 2
                continue
            if glyph == "«":
                depth += 1
            elif glyph == "»":
                depth -= 1
                if depth == 0:
                    self.at += 1
                    return "".join(pieces)
            pieces.append(glyph)
            self.at += 1
        raise Unreadable(self.text)

    def integer(self):
        text = self.string()
        if not text.lstrip("-").isdigit():
            raise Unreadable(text)
        return int(text)

    def decimal(self):
        text = self.string()
        whole, point, fraction = text.partition(".")
        if not (point and whole.lstrip("-").isdigit() and fraction.isdigit()):
            raise Unreadable(text)
        return float(text)

    def option(self, read):
        name, carries = self.head()
        if name == "None" and not carries:
            return None
        if name == "Some" and carries:
            return read()
        raise Unreadable(name)


def string(value):
    if value and not any(glyph.isspace() or glyph in DELIMITERS for glyph in value):
        return value
    return "«" + value.replace("«", "\\«").replace("»", "\\»") + "»"


def decimal(value):
    return f"{value:.6f}"


def option(value, write):
    return "None" if value is None else "Some." + write(value)


def vector(items):
    return "[ " + " ".join(items) + " ]" if items else "[ ]"
