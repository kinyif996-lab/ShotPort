"""Build and run the transfer checks on macOS. All binaries and files are temporary."""
import argparse
from pathlib import Path
import subprocess
import sys
import tempfile

checks = Path(__file__).resolve().parent
src = checks.parent / "A7CTransfer"


def compile_check(name, sources, output):
    paths = [src / (s + ".swift") for s in sources]
    subprocess.run(["xcrun", "swiftc", "-swift-version", "6", "-O", *paths,
                    checks / (name + ".swift"), "-o", output], check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--extended", action="store_true", help="also exercise the real 20 s read timeout and memory bound")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="ShotPortCheck-") as directory:
        state = Path(directory) / "state"
        client = Path(directory) / "client"
        shared = ["CameraTransport", "WirelessTransfer"]
        compile_check("StateCheck", shared + ["CameraRouteQueue", "USBCatalog", "ImportedAssetStore",
                                                  "PhotoImportFormat", "PhotoPreviewIndex"], state)
        subprocess.run([state], check=True)
        compile_check("TransferCheck", shared + ["PTPIPTransport", "PTPIPWire"], client)
        test = [sys.executable, checks / "check_wireless.py", client]
        subprocess.run(test, check=True)
        subprocess.run(test + ["model", "normal", "busy", "small", "--mode", "compare", "--size", "44576768"], check=True)
        subprocess.run(test + ["split", "model", "busyPartial", "cancel", "--mode", "classic"], check=True)
        if args.extended:
            subprocess.run(test + ["timeout"], check=True)
            subprocess.run(test + ["model", "--size", str(192 * 1024**2), "--rate", "12"], check=True)
    print("All local checks passed.")


if __name__ == "__main__":
    main()
