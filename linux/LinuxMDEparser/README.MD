# LinuxMDEparser
Microsoft Defender Endpoint Log Parser for Linux.

# About
The LinuxMDEparser is a tool that allows you to export or parse MDE for Linux log files to UTF-8 CSV, which can be opened in Excel, making it easier to filter and search the logs. After collecting the MDE logs from any Linux machine, you can then run this tool on your Windows/Linux machine.

# Usage
python3 main.py {Command} <option>

EX: 

`python3 main.py real-time-protection --convert`

`python3 main.py wdavhistory -h`

Make sure you run it from the folder where the log file is located. The CSV is written in that folder only after a successful conversion. Fields that first appear in later records become additional columns; a missing field produces an empty cell. An empty, invalid, or unreadable input produces a nonzero exit status without replacing an existing CSV.

Files are included when you collect the Linux - "mdatp diagnostic create" command in Linux, except for real_time_protection.json - this one needs to be collected locally in a terminal window:

`mdatp diagnostic real-time-protection-statistics --output json > real_time_protection.json`

More details https://docs.microsoft.com/en-us/windows/security/threat-protection/microsoft-defender-atp/linux-support-perf

# Help
You can always check the available options by running: `LinuxMDEparser -h`

usage: LinuxMDEparser [command] [--option]

optional arguments:
  -h, --help            show this help message and exit

Commands:
  {wdavhistory,real-time-protection}
                        Choose log filename to convert
    wdavhistory         File can be found on /var/opt/microsoft/mdatp/wdavhistory from MDE logs folder
    real-time-protection
                        Troubleshoot performance issues for Microsoft Defender

# Dependencies
Run from source with Python 3.7 or later. No third-party packages are required for conversion.

Run the offline regression tests from this tool's folder with `python3 -m unittest -v test_converter`.

# Compiling tool using pyinstaller
    
`pip install pyinstaller`

`pyinstaller -F -n LinuxMDEparser`

pyinstaller produces a standalone executable as dist/LinuxMDEparser.exe

For a compilied version of the latest release, please check "dist" folder or https://aka.ms/LinuxMDEparser

# To-Do
Allow for special characters such as Chinese
