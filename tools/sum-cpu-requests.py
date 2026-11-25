"""Sum the CPU requests of every Deployment in a rendered manifest stream.

Requests, not limits. A quota is enforced against requests, and limits are
typically much larger (500m against 100m here), so summing limits reports a
working configuration as over quota. Uses document boundaries so a limit in one
object can never be attributed to another.
"""
import re
import sys

total_millicores = 0
for document in re.split(r"(?m)^---$", sys.stdin.read()):
    if "kind: Deployment" not in document:
        continue
    replicas = re.search(r"(?m)^\s+replicas:\s*(\d+)\s*$", document)
    count = int(replicas.group(1)) if replicas else 1
    request = re.search(r"(?ms)^\s+requests:\s*\n\s+cpu:\s*(\d+)m\s*$", document)
    if request:
        total_millicores += int(request.group(1)) * count

print(total_millicores)
