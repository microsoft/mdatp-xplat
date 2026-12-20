import sys
import argparse
import csv
import json2excel

# Main Menu
parser = argparse.ArgumentParser(prog='LinuxMDEparser.exe', usage='%(prog)s [command] [--option]')
subparsers = parser.add_subparsers(dest='Commands', title='Commands', help='Choose log filename to convert')
subparsers.required=True

# wdavhistory sub menu
wdavhistory = subparsers.add_parser('wdavhistory', help='File can be found on /var/opt/microsoft/mdatp/wdavhistory from MDE logs folder')
wdavhistory.add_argument('--convert', dest='convert', help='Converts wdavhistory to wdavhistory.csv', action='store_true')

# real-time-protection.json sub menu
wdavhistory = subparsers.add_parser('real-time-protection', help='Troubleshoot performance issues for Microsoft Defender')
wdavhistory.add_argument('--convert', dest='convert', help='Converts real_time_protection.json to real_time_protection.csv', action='store_true')

if len(sys.argv) <= 1:
    sys.argv.append('--help')

args = parser.parse_args()

# wdavhistory
def convert_or_exit(input_name, output_name):
    try:
        json2excel.Json2excel(input_name, output_name).json2excel()
    except (OSError, ValueError, csv.Error) as error:
        parser.exit(1, f'Conversion failed: {error}\n')


if args.Commands == 'wdavhistory':
    if args.convert:
        convert_or_exit('wdavhistory', 'wdavhistory.csv')
    else:
        parser.print_help(sys.stderr)

elif args.Commands == 'real-time-protection':
    if args.convert:
        convert_or_exit('real_time_protection.json', 'real_time_protection.csv')
    else:
        parser.print_help(sys.stderr)

else:
    parser.print_help(sys.stderr)
