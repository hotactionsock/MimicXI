"""Character avatars drawn here, not fetched: a head-and-shoulders emblem per
race (1 Hume m, 2 Hume f, 3 Elvaan m, 4 Elvaan f, 5 Tarutaru m, 6 Tarutaru f,
7 Mithra, 8 Galka) as a small SVG. The face number (0-23: eight faces, each
with two hair colours, plus eight more) picks the skin tone, hair colour and
backdrop, so adventurers of the same race still look apart.

    svg(race, face) -> str     (served at /face-icon/<race>/<face>, app.py)
"""

SKIN = ['#f1d2b6', '#e3b994', '#c99872', '#a8754f']
HAIR = ['#2b2320', '#5a3a24', '#8a5a2b', '#c99a4f', '#e8d8a8', '#9a9aa6', '#7a2e2e', '#3f4a6b']
BACKDROP = {  # per race: (top, bottom)
    1: ('#2c3e5c', '#16202f'), 2: ('#3c2c5c', '#1d162f'), 3: ('#2c4c46', '#14251f'), 4: ('#2c4c5c', '#142530'),
    5: ('#5c4a2c', '#2f2416'), 6: ('#5c3c2c', '#2f1d16'), 7: ('#4c2c3c', '#25141d'), 8: ('#3c3c2c', '#1f1f16'),
}

SHOULDERS = 'M12 64 C12 50 21 45 32 45 C43 45 52 50 52 64 Z'
SHOULDERS_WIDE = 'M6 64 C6 48 18 42 32 42 C46 42 58 48 58 64 Z'
SHOULDERS_SMALL = 'M18 64 C18 54 24 50 32 50 C40 50 46 54 46 64 Z'


def _parts(race, skin, hair):
    """SVG elements for one race: hair behind, body, head, ears, hair in front."""
    female = race in (2, 4, 6, 7)
    out = []
    if race in (1, 2):  # Hume
        if female:
            out.append('<path d="M19 27 C19 14 45 14 45 27 L46 46 C40 49 24 49 18 46 Z" fill="%s"/>' % hair)
        out += ['<path d="%s" fill="%s"/>' % (SHOULDERS, skin),
                '<ellipse cx="32" cy="29" rx="11" ry="13" fill="%s"/>' % skin,
                '<path d="M21 26 C21 13 43 13 43 26 C39 20 25 20 21 26 Z" fill="%s"/>' % hair]
    elif race in (3, 4):  # Elvaan: tall, pointed ears
        if female:
            out.append('<path d="M21 24 C21 9 43 9 43 24 L45 48 C39 51 25 51 19 48 Z" fill="%s"/>' % hair)
        out += ['<path d="%s" fill="%s"/>' % (SHOULDERS, skin),
                '<path d="M22 28 L12 19 L23 33 Z" fill="%s"/>' % skin,
                '<path d="M42 28 L52 19 L41 33 Z" fill="%s"/>' % skin,
                '<ellipse cx="32" cy="27" rx="10" ry="15" fill="%s"/>' % skin,
                '<path d="M22 23 C22 9 42 9 42 23 C38 16 26 16 22 23 Z" fill="%s"/>' % hair]
    elif race in (5, 6):  # Tarutaru: big round head, little body
        out += ['<path d="%s" fill="%s"/>' % (SHOULDERS_SMALL, skin)]
        if female:
            out += ['<circle cx="15" cy="34" r="6" fill="%s"/>' % hair, '<circle cx="49" cy="34" r="6" fill="%s"/>' % hair]
        out += ['<ellipse cx="18" cy="31" rx="3.5" ry="4.5" fill="%s"/>' % skin,
                '<ellipse cx="46" cy="31" rx="3.5" ry="4.5" fill="%s"/>' % skin,
                '<ellipse cx="32" cy="31" rx="14" ry="14" fill="%s"/>' % skin,
                '<path d="M18 28 C18 13 46 13 46 28 C40 21 24 21 18 28 Z" fill="%s"/>' % hair]
        if not female:
            out.append('<circle cx="32" cy="13" r="4.5" fill="%s"/>' % hair)
    elif race == 7:  # Mithra: cat ears
        out += ['<path d="M20 27 C20 15 44 15 44 27 L45 44 C39 47 25 47 19 44 Z" fill="%s"/>' % hair,
                '<path d="%s" fill="%s"/>' % (SHOULDERS, skin),
                '<path d="M21 21 L22 7 L31 16 Z" fill="%s"/>' % hair,
                '<path d="M43 21 L42 7 L33 16 Z" fill="%s"/>' % hair,
                '<path d="M23 18 L23.5 11 L28 16 Z" fill="%s"/>' % skin,
                '<path d="M41 18 L40.5 11 L36 16 Z" fill="%s"/>' % skin,
                '<ellipse cx="32" cy="29" rx="10.5" ry="12" fill="%s"/>' % skin,
                '<path d="M21.5 26 C21.5 15 42.5 15 42.5 26 C38 20 26 20 21.5 26 Z" fill="%s"/>' % hair]
    else:  # Galka: broad, ponytail
        out += ['<path d="M44 22 C54 24 56 36 50 44 C49 36 47 30 43 27 Z" fill="%s"/>' % hair,
                '<path d="%s" fill="%s"/>' % (SHOULDERS_WIDE, skin),
                '<ellipse cx="32" cy="29" rx="14" ry="13" fill="%s"/>' % skin,
                '<path d="M19 25 C19 13 45 13 45 25 C40 20 24 20 19 25 Z" fill="%s"/>' % hair,
                '<path d="M22 27 L30 25 M42 27 L34 25" stroke="%s" stroke-width="2" stroke-linecap="round"/>' % hair]
    return out


def svg(race, face):
    race = race if race in BACKDROP else 1
    face = face if isinstance(face, int) and face >= 0 else 0
    skin = SKIN[(face // 2) % len(SKIN)]
    hair = HAIR[(face * 3 + race) % len(HAIR)]
    top, bottom = BACKDROP[race]
    return ('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64" width="64" height="64">'
            '<defs><linearGradient id="bg" x1="0" y1="0" x2="0" y2="1">'
            '<stop offset="0" stop-color="%s"/><stop offset="1" stop-color="%s"/></linearGradient></defs>'
            '<rect width="64" height="64" fill="url(#bg)"/>%s</svg>') % (top, bottom, ''.join(_parts(race, skin, hair)))
