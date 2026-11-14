"""Generates tools/web_creator/site/status-effects.json from data/status_effects.yaml:
{ "<id>": ["Name", "b" | "d" | "o"] } - a buff, a debuff or other - for the
watch page's status effect badges (watch.html fxBadges).

    python tools/gen_status_effects_json.py
"""
import json
import os
import re

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
text = open(os.path.join(ROOT, 'data', 'status_effects.yaml'), encoding='utf-8').read()
body = text[text.index('\nstatus_effects:'):]

# Debuffs the flags don't give away (no 'waltzable' / 'erasable').
DEBUFFS = {
    'weakness', 'sleep_i', 'sleep_ii', 'lullaby', 'petrification', 'stun', 'terror', 'bind', 'charm_i', 'charm_ii',
    'doom', 'amnesia', 'mute', 'encumbrance_i', 'encumbrance_ii', 'bust', 'max_hp_down', 'max_mp_down', 'impairment',
    'dia', 'bio', 'helix', 'requiem', 'elegy', 'threnody', 'lethargic_daze_1', 'sluggish_daze_1', 'weakened_daze_1',
    'level_restriction', 'curse_i', 'curse_ii', 'bane', 'plague', 'disease', 'zombie', 'flash', 'addle', 'nocturne',
    'inhibit_tp', 'str_down', 'dex_down', 'vit_down', 'agi_down', 'int_down', 'mnd_down', 'chr_down', 'accuracy_down',
    'attack_down', 'evasion_down', 'defense_down', 'magic_acc_down', 'magic_atk_down', 'magic_evasion_down',
    'magic_def_down', 'shock', 'rasp', 'choke', 'frost', 'burn', 'drown',
}
# Not buffs either: states, markers, food and the like.
OTHER = {'ko', 'food', 'signet', 'sanction', 'sigil', 'ionis', 'reraise', 'level_sync', 'mounted', 'chocobo', 'healing'}

out = {}
for m in re.finditer(r'^  ([a-z0-9_]+):\n((?:    .*\n|      .*\n|\s*\n)*)', body, re.M):
    key, block = m.group(1), m.group(2)
    idm = re.search(r'^    id:\s*(\d+)', block, re.M)
    if not idm:
        continue
    namem = re.search(r'^    name:\s*([a-z0-9_]+)', block, re.M)
    flags = set(re.findall(r'^      - ([a-z_]+)', block, re.M))
    pretty = ' '.join(w.upper() if re.fullmatch(r'i{1,3}|iv|v|vi', w) else w.capitalize() for w in key.split('_'))

    if key in OTHER:
        kind = 'o'
    elif key in DEBUFFS or flags & {'waltzable', 'erasable'} or key.endswith('_down') or 'daze' in key:
        kind = 'd'
    elif flags & {'dispelable', 'song', 'roll'} or key.endswith(('_boost', '_bonus', '_roll', '_samba')) or key.startswith('copy_image'):
        kind = 'b'
    else:
        kind = 'o'
    out[idm.group(1)] = [pretty, kind]

dest = os.path.join(ROOT, 'tools', 'web_creator', 'site', 'status-effects.json')
json.dump(out, open(dest, 'w', encoding='utf-8'), separators=(',', ':'))
kinds = {k: sum(1 for v in out.values() if v[1] == k) for k in 'bdo'}
print(len(out), 'effects', kinds)
