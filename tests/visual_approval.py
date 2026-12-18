"""A test user can accept one specified gesture without accepting anything else."""


class VisualApproval:
    def __init__(self, *lines):
        self.todo = list(lines)
        self.pending = {}

    def approve(self, request):
        if not self.todo or request["summary"] != self.todo[0]:
            return False
        assert not self.pending
        self.pending[request["cmd_id"]] = self.todo.pop(0)
        return True

    def validate(self, cmd):
        line = cmd["line"]
        if line == "hold mouse" or line.startswith(("click ", "double ", "drag ")):
            assert self.pending.pop(cmd["cmd_id"]) == line

    def finish(self):
        assert not self.pending and not self.todo
