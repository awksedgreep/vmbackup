#!/usr/bin/env python3

import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

from render_restore_xml import render


DOMAIN_XML = """<domain type='kvm'>
  <name>schr1</name>
  <uuid>0cc9d2c8-92c1-4c42-90d9-2496ccf0789b</uuid>
  <devices>
    <interface type='bridge'>
      <mac address='52:54:00:7e:1c:1c'/>
      <source bridge='br0'/>
    </interface>
    <interface type='bridge'>
      <mac address='52:54:00:46:13:e8'/>
      <source bridge='br-pods'/>
      <link state='up'/>
    </interface>
  </devices>
</domain>
"""


class RestoreXmlTests(unittest.TestCase):
    def render_xml(self, preserve_identity=False, link_down=False, xml=DOMAIN_XML):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "source.xml"
            output = Path(directory) / "output.xml"
            source.write_text(xml)
            render(source, output, "restored", preserve_identity, link_down)
            return ET.parse(output).getroot()

    def test_clone_gets_new_identity(self):
        root = self.render_xml()
        self.assertEqual(root.findtext("name"), "restored")
        self.assertIsNone(root.find("uuid"))
        self.assertEqual(root.findall("./devices/interface/mac"), [])

    def test_preserve_identity_keeps_uuid_and_macs(self):
        root = self.render_xml(preserve_identity=True, link_down=True)
        self.assertEqual(
            root.findtext("uuid"), "0cc9d2c8-92c1-4c42-90d9-2496ccf0789b"
        )
        self.assertEqual(
            [node.get("address") for node in root.findall("./devices/interface/mac")],
            ["52:54:00:7e:1c:1c", "52:54:00:46:13:e8"],
        )
        self.assertEqual(
            [node.get("state") for node in root.findall("./devices/interface/link")],
            ["down", "down"],
        )

    def test_preserve_identity_requires_saved_uuid(self):
        with self.assertRaisesRegex(ValueError, "no UUID"):
            self.render_xml(
                preserve_identity=True,
                xml="<domain><name>vm</name><devices/></domain>",
            )


if __name__ == "__main__":
    unittest.main()
