"""USB device worker for the SideLoading app.

Re-signing is handled in-process by ResignKit; this only reaches the phone,
which needs protocols that are only implemented in Python today. The process
emits newline-delimited JSON and handles no passwords or signing material.
"""
import argparse
import json
from pathlib import Path
import signal
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
import device_backend


def emit(kind, **payload):
    print(json.dumps(dict(type=kind, **payload), ensure_ascii=False), flush=True)


def parser():
    root = argparse.ArgumentParser(prog="device_cli")
    root.add_argument("--json", action="store_true", help="供 GUI 使用的逐行 JSON 事件")
    commands = root.add_subparsers(dest="command", required=True)
    commands.add_parser("environment", help="讀取 USB 手機清單")
    transfer = commands.add_parser("install-signed", help="安裝已簽署的 IPA 到 USB 手機")
    transfer.add_argument("--ipa", required=True)
    transfer.add_argument("--device", required=True)
    transfer.add_argument("--bundle-id", required=True)
    transfer.add_argument("--minimum-os", default="0")
    transfer.add_argument("--requires-developer-mode", action="store_true")
    return root


def execute(args, progress):
    if args.command == "environment":
        return device_backend.environment()
    progress("確認 USB 手機連線與許可…", "install")
    device_backend.validate_device(args.device)
    name = device_backend.install(args.ipa, args.device, args.bundle_id, args.minimum_os,
                                  lambda message: progress(message, "install"),
                                  requires_developer_mode=args.requires_developer_mode)
    return dict(deviceName=name)


def main(argv=None):
    args = parser().parse_args(list(sys.argv[1:] if argv is None else argv))

    def progress(message, stage):
        if args.json:
            emit("progress", message=message, stage=stage)
        else:
            print(message, file=sys.stderr, flush=True)

    try:
        result = execute(args, progress)
        if args.json:
            emit("result", data=result)
        else:
            print(json.dumps(result, ensure_ascii=False, indent=2))
        return 0
    except (KeyboardInterrupt, EOFError):
        message, code = "作業已取消。若已開始安裝，請在手機確認實際狀態。", 130
    except Exception as error:
        message, code = str(error), 1
    if args.json:
        emit("error", message=message)
    else:
        print("作業未完成：" + message, file=sys.stderr)
    return code


def interrupt(*_):
    raise KeyboardInterrupt()


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, interrupt)
    sys.exit(main())
