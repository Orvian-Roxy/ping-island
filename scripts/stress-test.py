#!/usr/bin/env python3
"""
Memory stress test for Ping Island.
Simulates session lifecycle via BridgeEnvelope protocol.

Usage:
    python3 scripts/stress-test.py [--sessions N] [--messages M] [--rounds R]
"""

import socket
import json
import time
import os
import sys
import argparse
import uuid

SOCKET_PATH = "/tmp/island.sock"

def send_envelope(envelope):
    """Send a BridgeEnvelope to the Ping Island socket server."""
    try:
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(5)
        sock.connect(SOCKET_PATH)
        payload = json.dumps(envelope) + "\n"
        sock.sendall(payload.encode("utf-8"))
        try:
            response = sock.recv(4096)
            return response.decode("utf-8") if response else None
        except socket.timeout:
            return None
        finally:
            sock.close()
    except (ConnectionRefusedError, FileNotFoundError, OSError) as e:
        return f"ERROR: {e}"

def base_envelope(session_key, cwd="/tmp", provider="claude"):
    """Base envelope with common fields."""
    return {
        "id": str(uuid.uuid4()),
        "provider": provider,
        "sessionKey": session_key,
        "cwd": cwd,
        "terminalContext": {
            "terminalProgram": "ghostty",
            "terminalBundleID": "com.mitchellh.ghostty",
            "tty": "/dev/ttys000",
        },
        "metadata": {"pid": str(os.getpid())},
        "sentAt": time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime()),
    }

def tool_use_envelope(session_key, tool_name, tool_input, tool_use_id):
    """PreToolUse event."""
    env = base_envelope(session_key)
    env["eventType"] = "PreToolUse"
    env["title"] = tool_name
    env["preview"] = json.dumps(tool_input)[:100]
    env["status"] = {"kind": "runningTool"}
    env["metadata"].update({
        "tool_name": tool_name,
        "tool_use_id": tool_use_id,
        "tool_input_json": json.dumps(tool_input),
    })
    return env

def tool_result_envelope(session_key, tool_use_id, output):
    """PostToolUse event."""
    env = base_envelope(session_key)
    env["eventType"] = "PostToolUse"
    env["title"] = "Tool Result"
    env["preview"] = output[:100]
    env["status"] = {"kind": "completed"}
    env["metadata"].update({
        "tool_use_id": tool_use_id,
        "tool_result": output,
    })
    return env

def notification_envelope(session_key, message):
    """Notification event."""
    env = base_envelope(session_key)
    env["eventType"] = "Notification"
    env["title"] = "Status"
    env["preview"] = message[:100]
    env["metadata"]["notification_type"] = "status"
    return env

def stop_envelope(session_key):
    """Stop event to end session."""
    env = base_envelope(session_key)
    env["eventType"] = "Stop"
    env["title"] = "Session Ended"
    env["status"] = {"kind": "completed"}
    return env

def get_memory_mb():
    """Get Ping Island memory usage in MB using footprint (accurate) or ps (fallback)."""
    try:
        import subprocess
        # Get PID
        result = subprocess.run(["pgrep", "-f", "MacOS/Ping Island"], capture_output=True, text=True)
        pid = result.stdout.strip().split("\n")[0]
        if not pid:
            return None

        # Try footprint first (accurate)
        try:
            result = subprocess.run(["footprint", pid], capture_output=True, text=True, timeout=5)
            for line in result.stdout.split("\n"):
                if "TOTAL" in line:
                    # Format: "  36 MB      20 MB        32 KB       8288    TOTAL"
                    parts = line.split()
                    for i, part in enumerate(parts):
                        if part == "MB" and i > 0:
                            return int(parts[i-1])
        except (subprocess.TimeoutExpired, FileNotFoundError):
            pass

        # Fallback to ps RSS
        result = subprocess.run(["ps", "-p", pid, "-o", "rss="], capture_output=True, text=True)
        return int(result.stdout.strip()) // 1024
    except Exception:
        pass
    return None

def stress_test(num_sessions, messages_per_session, num_rounds):
    """Run stress test: create sessions, send messages, destroy, repeat."""
    print(f"=== Stress Test ===")
    print(f"Sessions: {num_sessions}, Messages/session: {messages_per_session}, Rounds: {num_rounds}")
    print()

    mem_start = get_memory_mb()
    print(f"Initial memory: {mem_start}MB")
    peak = mem_start or 0

    for rnd in range(num_rounds):
        print(f"\n--- Round {rnd + 1}/{num_rounds} ---")
        session_ids = []

        # Create sessions (send initial notification)
        for i in range(num_sessions):
            sid = f"stress-{rnd}-{i}-{int(time.time())}"
            session_ids.append(sid)
            send_envelope(notification_envelope(sid, "Session started"))
            print(f"  Created {sid}")
        time.sleep(0.3)

        # Send tool use/result pairs
        for sid in session_ids:
            for msg in range(messages_per_session):
                tid = f"tool_{sid}_{msg}"
                send_envelope(tool_use_envelope(sid, "Bash", {"command": f"echo test_{msg}"}, tid))
                send_envelope(tool_result_envelope(sid, tid, f"Output {msg}. " * 3))
                if msg % 20 == 0:
                    send_envelope(notification_envelope(sid, f"Step {msg}/{messages_per_session}"))

        print(f"  Sent {messages_per_session * num_sessions} message pairs")
        mem = get_memory_mb()
        peak = max(peak, mem or 0)
        print(f"  Memory: {mem}MB (peak: {peak}MB)")

        # Stop sessions
        for sid in session_ids:
            send_envelope(stop_envelope(sid))
        print(f"  Stopped {num_sessions} sessions")

        time.sleep(1)
        mem = get_memory_mb()
        print(f"  Memory after stop: {mem}MB")

    # Wait for liveness sweep
    print(f"\nWaiting 35s for liveness sweep...")
    time.sleep(35)
    mem_final = get_memory_mb()
    print(f"Memory after sweep: {mem_final}MB")

    print(f"\n=== Results ===")
    print(f"Start: {mem_start}MB, Peak: {peak}MB, Final: {mem_final}MB")
    print(f"Delta: {(mem_final or 0) - (mem_start or 0):+d}MB")

def main():
    parser = argparse.ArgumentParser(description="Memory stress test for Ping Island")
    parser.add_argument("--sessions", type=int, default=5, help="Concurrent sessions (default: 5)")
    parser.add_argument("--messages", type=int, default=50, help="Messages per session (default: 50)")
    parser.add_argument("--rounds", type=int, default=3, help="Create/destroy rounds (default: 3)")
    args = parser.parse_args()

    if not os.path.exists(SOCKET_PATH):
        print(f"ERROR: Socket not found at {SOCKET_PATH}")
        print("Is Ping Island running?")
        sys.exit(1)

    stress_test(args.sessions, args.messages, args.rounds)

if __name__ == "__main__":
    main()
