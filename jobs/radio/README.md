# Advent of Reps Radio

A two-to-three-minute sports-radio episode for every finished duel, with two hosts: Bruno
(play by play, Italian-accented English) and Kev (American color commentator). The plan is in
`Advent of Reps Radio plan.md`; the hosts' rules are in `STYLE.md`.

## One run

```sh
pip install -r jobs/radio/requirements.txt          # ffmpeg is used if installed
python3 -m jobs.radio pending --out /tmp/radio       # one packet per duel that needs an episode
# write /tmp/radio/<duel_id>.script.json from its packet, following STYLE.md
python3 -m jobs.radio check   /tmp/radio/<id>.packet.json /tmp/radio/<id>.script.json
python3 -m jobs.radio produce /tmp/radio/<id>.packet.json /tmp/radio/<id>.script.json
python3 -m jobs.radio fail    /tmp/radio/<id>.packet.json --error "what went wrong"
```

Each command prints one JSON object and logs to stderr. Exit codes: 0 done, 1 database,
network, voice or mix failure, 2 settings (a key is missing or wrong, or ElevenLabs refuses
the account: out of credits, the key's credit limit reached), 3 the script fails the checks
(`check` lists every error). Exit 2 is never recorded with `fail`, so a duel waiting while the
account is out of credits keeps all its tries and gets its episode once credits are back.

- `pending`: the duels from December 18 that are over for both athletes and have no ready
  episode (fewer than 3 failed tries). Nothing pending prints `"count": 0`.
- `packet DUEL_ID --out DIR`: the packet of one duel, for a re-run by hand.
- `check`: shape, length (400 spoken words, numbers counted as said), every number and time
  in the packet, both athletes named, Bruno's "amici e amiche" at both ends, applause
  in the opening, the effects within their limits.
- `produce`: voices every line (ElevenLabs, cached in `DIR/clips`), mixes them with the
  jingle and the effects (the talk never waits for an effect: each starts under the end of
  its line and is ducked under the voices that follow), uploads the MP3 to the `radio`
  bucket and publishes it. `--hidden` publishes for the preview link only
  (`radio.html?preview=<id>`); `--dry-run` stops after the mix.
- `sfx [--force]`: generates the missing sound effects (see Data).
- `fail`: records a failed try. The third failure marks the episode failed for good.

## Settings

- `AOR_MAILER_KEY`: the database key of the email jobs; it also authorizes the radio.
- `ELEVENLABS_API_KEY`: the voices.
- Both come from the environment, or from the project's `.env`. Never print them.

## Data

- `supabase/radio.sql`: the `radio_episodes` table, `radio_pending`, `radio_packet`,
  `radio_publish`, `radio_fail` (mailer key), `radio_list` and `radio_episode` (public) and
  the `radio` bucket. Tests: `tests/test_radio.sql`.
- The play by play comes from `progress_log`. For December 18, when that record started in
  the afternoon, `timelines/<duel_id>.json` holds the athletes' own account of the morning.
- `sfx/`: the sound effects (`CUES` in `radio.py`: jingle, applause, cheer, crowd roar, laugh,
  ooh, rimshot, drumroll, airhorn), some in 2 or 3 variants (`laugh-2.mp3`, ...) that an episode
  takes in turn. `python3 -m jobs.radio sfx` makes the missing ones with ElevenLabs sound
  generation from the prompts in `CUES` (`--force`: all of them again). To add an effect,
  add it to `CUES`, run `sfx`, and give it a label in `docs/assets/js/radio.js`; the
  database accepts any lowercase cue name.
- Voices: `VOICES` in `radio.py` (Bruno: "Antonio - Lively, Engaging and Energetic" from the
  voice library; Kev: "Roger"). Model `eleven_v3`, which reads audio tags like `[excited]`.
