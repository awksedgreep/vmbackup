#!/usr/bin/env python3
"""Render a restored libvirt definition with an explicit identity policy."""

import argparse
import sys
import xml.etree.ElementTree as ET


def render(input_path, output_path, name, preserve_identity, link_down):
    tree = ET.parse(input_path)
    root = tree.getroot()

    name_node = root.find("name")
    if name_node is None:
        raise ValueError("saved domain XML has no name")
    name_node.text = name

    uuid_node = root.find("uuid")
    if preserve_identity:
        if uuid_node is None or not (uuid_node.text or "").strip():
            raise ValueError("saved domain XML has no UUID to preserve")
    elif uuid_node is not None:
        root.remove(uuid_node)

    for interface in root.findall("./devices/interface"):
        mac = interface.find("mac")
        if not preserve_identity and mac is not None:
            interface.remove(mac)
        if link_down:
            link = interface.find("link")
            if link is None:
                link = ET.SubElement(interface, "link")
            link.set("state", "down")

    if hasattr(ET, "indent"):
        ET.indent(tree, space="  ")
    tree.write(output_path, encoding="unicode", xml_declaration=False)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--input", required=True)
    parser.add_argument("--output", required=True)
    parser.add_argument("--name", required=True)
    parser.add_argument("--preserve-identity", action="store_true")
    parser.add_argument("--link-down", action="store_true")
    args = parser.parse_args()
    try:
        render(
            args.input,
            args.output,
            args.name,
            args.preserve_identity,
            args.link_down,
        )
    except (ET.ParseError, OSError, ValueError) as error:
        print(f"Unable to render restored domain XML: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
