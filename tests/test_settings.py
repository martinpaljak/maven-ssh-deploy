#!/usr/bin/env python3
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import settings  # noqa: E402


class SettingsTest(unittest.TestCase):
    # What setup-java leaves behind, plus a comment nobody else may drop.
    EXISTING = """<?xml version='1.0' encoding='UTF-8'?>
<settings xmlns="http://maven.apache.org/SETTINGS/1.0.0">
  <!-- corporate mirror, do not remove -->
  <interactiveMode>false</interactiveMode>
  <servers>
    <server>
      <id>github</id>
      <username>${env.GITHUB_ACTOR}</username>
      <password>${env.GITHUB_TOKEN}</password>
    </server>
  </servers>
</settings>
"""

    def test_adds_only_an_active_plugin_repository(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "settings.xml"
            path.write_text(self.EXISTING)

            settings.main("https://repo.example.test/maven/", str(path))
            settings.main("https://repo2.example.test/maven/", str(path))

            self.assertIn("corporate mirror, do not remove", path.read_text())
            root = ET.parse(path).getroot()
            ns0 = {"s": settings.namespace(root)}
            self.assertEqual(root.findtext("s:servers/s:server/s:id", namespaces=ns0), "github")
            self.assertEqual(root.findtext("s:interactiveMode", namespaces=ns0), "false")
            ns = {"s": settings.namespace(root)}
            profile = root.find("s:profiles/s:profile", ns)
            self.assertIsNotNone(profile)
            self.assertEqual(profile.findtext("s:id", namespaces=ns), settings.PROFILE_ID)
            self.assertIsNone(profile.find("s:repositories", ns))
            self.assertEqual(
                profile.findtext(
                    "s:pluginRepositories/s:pluginRepository/s:url", namespaces=ns
                ),
                "https://repo2.example.test/maven/",
            )
            self.assertEqual(
                root.findall("s:activeProfiles/s:activeProfile", ns)[0].text,
                settings.PROFILE_ID,
            )
            self.assertEqual(len(root.findall("s:profiles/s:profile", ns)), 1)


if __name__ == "__main__":
    unittest.main()
