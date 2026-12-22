"""User-directed web requests. No model actions, history lookups or browser inspection."""
from __future__ import annotations

from urllib.parse import urlencode, urlsplit

# A conservative offline set for inferring a site from speech. Ambiguous
# endings such as .app, .md, .mov and .zip require an explicit HTTPS URL.
_WEB_ENDINGS = frozenset("""
    com org net edu gov mil int info biz name pro aero coop museum travel mobi
    ai io dev tech cloud online site website store shop blog news media design
    digital agency studio software tools space world live video tv fm music
    art photography gallery game games club network systems solutions company
    services support center today life wiki xyz link work jobs email finance
    technology business social chat global international
    education school science health law london paris tokyo asia cat eu me co
    ae ar at au be bg br ca ch cl cn cz de dk ee eg es fi fr gr hk hr hu id ie
    il in is it jp ke kr lt lu lv mx my ng nl no nz pe ph pk pl pt ro ru sa se
    sg si sk th tr tw ua uk us vn za
""".split())
_BUNDLE_PREFIXES = frozenset(("com", "org", "net", "io"))
_LOCAL_ENDINGS = frozenset(("local", "localdomain", "localhost", "test", "invalid", "lan", "internal"))
_CONNECTORS = frozenset(("and", "or", "then", "also", "before", "after", "without", "instead",
                         "but", "if", "while", "my", "our", "this", "these", "those", "that",
                         "clipboard", "selected", "there", "password", "passcode"))
_LOCAL_CONTEXT = frozenset(("the", "a", "an", "another", "this", "new", "current", "same", "notes",
                            "mail", "files", "history", "calendar", "tab", "window", "screen", "gmail",
                            "outlook", "slack", "teams", "finder", "explorer", "onedrive", "messages",
                            "inbox", "drive", "browser", "folder", "document", "edge", "firefox", "chrome"))


def _web_address(raw: str) -> str | None:
    if (not raw.isascii() or not raw.isprintable() or len(raw) > 2048
            or any(c in raw for c in ' "<>\\{}|^' + chr(96))):
        return None
    explicit = raw.lower().startswith("https://")
    address = raw if explicit else "https://" + raw
    try:
        parts = urlsplit(address)
    except ValueError:
        return None
    host = parts.netloc.lower()
    labels = host.split(".")
    if (len(labels) < 2 or len(host) > 253 or not 2 <= len(labels[-1]) <= 24
            or not labels[-1].isalpha() or labels[-1] in _LOCAL_ENDINGS):
        return None
    # Reverse-domain app IDs may themselves end in a common web suffix.
    if not explicit and (labels[-1] not in _WEB_ENDINGS or
                         (len(labels) >= 3 and labels[0] in _BUNDLE_PREFIXES)):
        return None
    if any(not (1 <= len(label) <= 63 and label[0].isalnum() and label[-1].isalnum()
                and all(c.isalnum() or c == "-" for c in label)) for label in labels):
        return None
    # Rebuilding from parsed fields drops empty query and fragment markers.
    return "https://" + host + address[len("https://") + len(host):]


def _subject(raw: str) -> str | None:
    if not raw or not raw.isprintable() or len(raw) > 300 or any(c in raw for c in ("@", "://", "\\")):
        return None
    if (raw[0], raw[-1]) in (('"', '"'), ("“", "”")):
        unquoted = raw[1:-1]
        return unquoted if unquoted.strip() and not any(c in unquoted for c in '"“”') else None
    if any(c in raw for c in (",", ";", "!", "?", ". ", '"', "“", "”")):
        return None
    tokens = raw.casefold().split()
    if tokens[0] in {"it", "in", "on", "from", "within", "inside"} or _CONNECTORS.intersection(tokens):
        return None
    for prep, noun in zip(tokens, tokens[1:]):
        if prep in ("in", "on", "from", "within", "inside") and noun in _LOCAL_CONTEXT:
            return None
    return raw


def web_request(text: str, names: dict[str, str]) -> tuple[str, str] | None:
    """Parse one complete request, preserving the case of paths and search terms."""
    if not text.isprintable():
        return None
    original = text.split()
    tokens = [w.casefold() for w in original]
    start, end = 0, len(tokens)
    while start < end:
        if tokens[start].rstrip(",") in ("hey", "hello", "hi", "cloudy", "okay", "ok", "please", "just", "um", "uh"):
            start += 1
        elif tokens[start] in ("can", "could", "would", "will") and tokens[start+1:start+2] == ["you"]:
            start += 2
        else:
            break
    if end - start < 2:
        return None
    # Normalize the final command word for browser names and search terms.
    # Leave the original token intact until we know whether it's an address.
    if tokens[-1].rstrip(".?!") in ("please", "thanks"):
        end -= 1
    if end - start < 2:
        return None
    final = end - 1
    word = original[final]
    if end < len(original):
        word = word.removesuffix(",")
    if word.endswith((".", "?", "!")):
        word = word[:-1]
    tokens[final] = word.casefold()
    if not word:
        return None

    def take(*sequence):
        nonlocal start
        n = len(sequence)
        if start + n <= end and tokens[start:start+n] == list(sequence):
            start += n
            return True
        return False

    # Longest match first so a qualifier never becomes part of a query.
    lengths = sorted({len(name.split()) for name in names}, reverse=True)

    def browser_prefix():
        nonlocal start
        for n in lengths:
            if start+n >= end:
                continue
            browser = names.get(" ".join(tokens[start:start+n]).removesuffix(","))
            if browser:
                comma = tokens[start+n-1].endswith(",")
                start += n
                return browser, comma
        return "", False

    browser = ""
    if take("in"):
        browser, _ = browser_prefix()
        if not browser:
            return None
    for n in lengths:
        if end-start <= n+1 or tokens[end-n-1] not in ("in", "using", "with", "on"):
            continue
        match = names.get(" ".join(tokens[end-n:end]))
        if match:
            if browser:
                return None
            browser = match
            end -= n + 1
            break

    def destination():
        if start != end - 1:
            return None
        raw = original[start]
        # Only a bare host can lose a sentence mark. Once a path, query
        # or fragment starts, even its final punctuation is literal.
        explicit = raw.lower().startswith("https://")
        remainder = raw[len("https://"):] if explicit else raw.removesuffix("?")
        if start == final and not any(c in remainder for c in "/?#"):
            raw = word
        address = _web_address(raw)
        return (address, browser or "browser") if address else None

    if take("open") or take("go", "to") or take("visit") or take("launch"):
        if start == end - 1:
            return destination()
        if browser:
            return None
        browser, comma = browser_prefix()
        if not browser:
            return None
        if take("and"):
            take("then")
        elif not take("then") and not comma:
            return None
        if take("open") or take("go", "to") or take("visit"):
            return destination()

    if not take("search"):
        return None
    original[final] = word
    video = take("youtube") or take("you", "tube")
    explicit = video or take("google") or take("the", "web")
    has_for = take("for")
    if end - start > 2 and tokens[end-2] == "on" and tokens[end-1] in ("youtube", "google"):
        if explicit:
            return None
        explicit, video = True, tokens[end-1] == "youtube"
        end -= 2
    # "Search Notes for X" is in-app search. Do not send it to a website.
    if start >= end or not (explicit or browser) or (not has_for and "for" in tokens[start:end]):
        return None
    subject = _subject(" ".join(original[start:end]))
    if not subject:
        return None
    url = ("https://www.youtube.com/results?" + urlencode({"search_query": subject}) if video else
           "https://www.google.com/search?" + urlencode({"q": subject}))
    return (url, browser or "browser") if len(url) <= 2048 else None
