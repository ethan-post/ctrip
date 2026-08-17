"""
Run a Decagon tool body locally.

Tools in this repo are authored for the Decagon tool editor, which means the
file is a bare body -- no function def, no `from lib import ...` -- that Decagon
wraps in `_execute_wrapper` and calls with the configured variables injected as
locals, plus `Conversation` as a global.

This module reproduces that model so the CLI and the test suite exercise the
exact bytes you paste into the editor, rather than a lookalike.
"""
import sys
import textwrap


class LocalConversation:
    """Stands in for the injected Conversation global."""

    def __init__(self, verbose=True):
        self.verbose = verbose
        self.errors = []
        self.metadata = {}

    def log_error(self, name, payload=None, status_code=None):
        self.errors.append({"name": name, "payload": payload, "status_code": status_code})
        if self.verbose:
            # stderr, so the CLI's stdout stays parseable JSON when a tool logs.
            print(f"[Conversation.log_error] {name}: {payload}", file=sys.stderr)

    def merge_metadata(self, metadata):
        self.metadata.update(metadata)
        if self.verbose:
            print(f"[Conversation.merge_metadata] {metadata}", file=sys.stderr)

    def set_metadata(self, key, value):
        self.metadata[key] = value
        if self.verbose:
            print(f"[Conversation.set_metadata] {key}={value}", file=sys.stderr)

    def __getattr__(self, item):
        raise AssertionError(f"tool called unexpected Conversation.{item}")


def execute_tool_body(source, injected, conversation):
    """
    Indent the tool body into a function whose parameters are the configured
    variables, then call it. Mirrors Decagon's `_execute_wrapper`.
    """
    names = sorted(injected)
    wrapper_src = (
        f"def _execute_wrapper({', '.join(names)}):\n"
        + textwrap.indent(source, "    ")
        + "\n"
    )
    namespace = {"Conversation": conversation}
    exec(compile(wrapper_src, "<decagon-tool>", "exec"), namespace)
    return namespace["_execute_wrapper"](**injected)
