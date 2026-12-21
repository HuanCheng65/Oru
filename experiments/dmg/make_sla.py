"""Writes the resources of an English license agreement for `hdiutil udifrez`.

Usage: python3 -I make_sla.py sla.plist && hdiutil udifrez -xml sla.plist '' -quiet <image>
"""
import plistlib
import struct
import sys


def pstr(s):
    b = s.encode('mac_roman')
    return bytes([len(b)]) + b


lpic = struct.pack('>HH', 0, 1) + struct.pack('>HHH', 0, 0, 0)
strings = ['English', 'Agree', 'Disagree', 'Print', 'Save...',
           'If you agree with the terms of this license, press "Agree" to install the software.']
strn = struct.pack('>H', len(strings)) + b''.join(pstr(s) for s in strings)
text = 'OruTest License\n\nYou may test this software.\n'.encode('mac_roman')
res = {
    'LPic': [{'Attributes': '0x0000', 'Data': lpic, 'ID': '5000', 'Name': ''}],
    'STR#': [{'Attributes': '0x0000', 'Data': strn, 'ID': '5000', 'Name': 'English'}],
    'TEXT': [{'Attributes': '0x0000', 'Data': text, 'ID': '5000', 'Name': 'English SLA'}],
}
with open(sys.argv[1], 'wb') as f:
    plistlib.dump(res, f)
