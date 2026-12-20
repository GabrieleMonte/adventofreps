"""Command line of Advent of Reps Radio: python3 -m jobs.radio <command> (see README.md).

Each command prints one JSON object to stdout and logs to stderr. Exit codes: 0 done,
1 database, network, voice or mix failure, 2 settings (also ElevenLabs out of credits),
3 the script fails the checks.
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

from jobs import common
from jobs.radio import radio


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog='python3 -m jobs.radio')
    commands = parser.add_subparsers(dest='command', required=True)

    pending = commands.add_parser('pending', help='write a packet for each duel that needs '
                                                   'an episode')
    pending.add_argument('--out', metavar='DIR', required=True)

    packet = commands.add_parser('packet', help='write the packet of one duel, by id')
    packet.add_argument('duel_id')
    packet.add_argument('--out', metavar='DIR', required=True)

    check = commands.add_parser('check', help='check a script against its packet')
    check.add_argument('packet', metavar='DIR/ID.packet.json')
    check.add_argument('script', metavar='DIR/ID.script.json')

    produce = commands.add_parser('produce', help='voice, mix, upload and publish')
    produce.add_argument('packet', metavar='DIR/ID.packet.json')
    produce.add_argument('script', metavar='DIR/ID.script.json')
    produce.add_argument('--hidden', action='store_true',
                         help='publish for the preview link only (radio.html?preview=ID)')
    produce.add_argument('--dry-run', action='store_true',
                         help='voice and mix only: no upload, nothing published')

    sfx = commands.add_parser('sfx', help='generate the missing sound effects in sfx/ '
                                           '(ElevenLabs credits)')
    sfx.add_argument('--force', action='store_true', help='make them all again')

    fail = commands.add_parser('fail', help='record a failed try at a duel\'s episode')
    fail.add_argument('packet', metavar='DIR/ID.packet.json')
    fail.add_argument('--error', required=True)

    return parser


def run(args: argparse.Namespace) -> tuple[dict, int]:
    if args.command == 'pending':
        reply = radio.database().rpc('radio_pending', {'p_key': radio.mailer_key()})
        files = [str(radio.write_packet(p, Path(args.out))) for p in reply['episodes']]
        return {'now': reply['now'], 'count': len(files), 'files': files}, common.EXIT_OK

    if args.command == 'packet':
        packet = radio.database().rpc('radio_packet', {'p_key': radio.mailer_key(),
                                                        'p_duel': args.duel_id})
        return {'file': str(radio.write_packet(packet, Path(args.out))),
                'is_over': packet['is_over']}, common.EXIT_OK

    if args.command == 'sfx':
        made = radio.make_sfx(force=args.force)
        return {'made': made, 'count': len(made)}, common.EXIT_OK

    packet = common.load_json(args.packet, 'packet')

    if args.command == 'check':
        verdict = radio.check_script(packet, common.load_json(args.script, 'script'))
        return verdict, common.EXIT_OK if verdict['ok'] else radio.EXIT_SCRIPT_REJECTED

    if args.command == 'produce':
        if not packet.get('is_over') and not args.hidden and not args.dry_run:
            raise common.ConfigError('The duel is not over yet: use --hidden or --dry-run.')

        summary = radio.produce(packet, common.load_json(args.script, 'script'),
                                Path(args.packet).resolve().parent, args.hidden, args.dry_run)
        return summary, common.EXIT_OK

    status = radio.database().rpc('radio_fail', {'p_key': radio.mailer_key(),
                                                  'p_duel': packet['duel_id'],
                                                  'p_error': args.error})
    return {'status': status}, common.EXIT_OK


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    common.setup_logging()
    radio.load_env_file()

    try:
        result, code = run(args)
    except common.ConfigError as exc:
        radio.log.error('%s: %s', args.command, exc)
        return common.EXIT_CONFIG
    except (common.DatabaseError, radio.RadioError, OSError, KeyError, ValueError) as exc:
        radio.log.error('%s: %s', args.command, exc)
        return common.EXIT_FAILED

    print(json.dumps(result, ensure_ascii=False))
    return code


if __name__ == '__main__':
    sys.exit(main())
