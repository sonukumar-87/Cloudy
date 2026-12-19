"""Run Cloudy on a Windows or Linux desktop."""
import argparse
from dataclasses import asdict
import json
import sys

from .commands import local_plan, request_shape
from .engine import Engine
from .planners import command_path, planner_for


def desktop():
    if sys.platform == "win32":
        from .windows import Desktop
    elif sys.platform == "linux":
        from .linux import Desktop
    else:
        raise RuntimeError("Use the Cloudy Mac app on macOS. This preview needs Windows or Linux.")
    return Desktop()


def main(argv=None):
    if sys.platform == "linux" and getattr(sys, "frozen", False):
        from . import wayland
        argv = sys.argv[1:] if argv is None else list(argv)
        if argv == [wayland._FROZEN_ARG]:
            return wayland._worker()

    parser = argparse.ArgumentParser(prog="python -m cloudy_portable", description=__doc__)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--doctor", action="store_true", help="Check local components without recording.")
    modes.add_argument("--plan", metavar="REQUEST", help="Print local routing only. No actions or model calls.")
    modes.add_argument("--run", metavar="REQUEST", help="Run one request from this terminal.")
    parser.add_argument("--provider", choices=("native", "codex", "ollama", "openai", "openrouter"),
                        default="native")
    parser.add_argument("--model", default="", help="Planner model ID. Optional for Codex.")
    parser.add_argument("--visual", action="store_true", help="Share visible window pixels, including overlapping content, with the selected planner.")
    parser.add_argument("--guide", action="store_true", help="Explain the first step without acting.")
    parser.add_argument("--no-welcome", action="store_true", help="Skip the setup window for this launch.")
    args = parser.parse_args(argv)
    if args.run is None and (args.visual or args.guide or args.provider != "native" or args.model):
        parser.error("Use these settings with --run. The window has its own controls.")
    if args.plan is not None:
        try:
            route = request_shape(args.plan)
        except ValueError as problem:
            parser.error(str(problem))
        print(json.dumps({"route": route, "actions": [asdict(a) for a in local_plan(args.plan) or ()]}))
        return 0
    try:
        adapter = desktop()
    except RuntimeError as problem:
        print(problem, file=sys.stderr)
        return 2
    if args.doctor:
        from . import voice
        print(json.dumps({"desktop": adapter.doctor(), "speech": voice.doctor(),
                          "codex_executable": bool(command_path())}, indent=2))
        return 0
    if args.run is None:
        try:
            from . import welcome
            from .gui import run
            if not args.no_welcome and welcome.should_show():
                run(adapter, first_run=True)
            else:
                run(adapter)
        except (ImportError, RuntimeError):
            print("Cloudy needs a graphical desktop and Python with Tk support.", file=sys.stderr)
            return 2
        return 0
    planner = None
    try:
        if request_shape(args.run) == "planner":
            planner = planner_for(args.provider, args.model)
        from .gui import _capture
        outcome = Engine(adapter, planner=planner, visual=args.visual, guide=args.guide,
                         grab=_capture).run(args.run)
        print(json.dumps(asdict(outcome)))
        return 0 if outcome.outcome in {"sent", "guide", "answer", "stopped"} else 1
    except ValueError as problem:
        parser.error(str(problem))
    except KeyboardInterrupt:
        return 130
    finally:
        if planner:
            planner.close()


if __name__ == "__main__":
    sys.exit(main())
