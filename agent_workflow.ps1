# agent_workflow.ps1
# Single-file Manager-Engineer agentic workflow

[CmdletBinding()]
param(
    [Parameter(Mandatory=$true)]
    [string]$Goal,

    [Parameter()]
    [int]$MaxIterations = 50,

    [Parameter()]
    [string]$LogFile = "agent_workflow_$(Get-Date -Format 'yyyyMMdd_HHmmss').log",

    [Parameter()]
    [string]$ResumeSession = $null,

    [Parameter()]
    [string]$ManagerModel = "opusplan",

    [Parameter()]
    [string]$EngineerModel = "opusplan"
)

# === HELPER FUNCTIONS ===

function Write-Log {
    param([string]$Message, [string]$Color = "White")
    $timestamp = Get-Date -Format "HH:mm:ss"
    $logEntry = "[$timestamp] $Message"
    Write-Host $logEntry -ForegroundColor $Color
    Add-Content -Path $LogFile -Value $logEntry
}

function Invoke-Claude {
    param(
        [string]$Prompt,
        [string]$SessionId = $null,
        [string]$AllowedTools = "Bash,Edit,Read,Write,Glob,Grep",
        [string]$Model = "opusplan"
    )

    # Use stream-json to get real-time events including tool calls
    # Save prompt to temp file to avoid quoting issues
    $tempPromptFile = [System.IO.Path]::GetTempFileName()
    $Prompt | Out-File -FilePath $tempPromptFile -Encoding utf8 -NoNewline

    if ($SessionId) {
        Write-Host "[CLAUDE] Resuming session $SessionId with model $Model..." -ForegroundColor Gray
        $claudeArgs = @("--allowedTools", $AllowedTools, "--model", $Model, "--output-format", "stream-json", "--include-partial-messages", "--verbose", "--resume", $SessionId)
    } else {
        Write-Host "[CLAUDE] Starting new session with model $Model..." -ForegroundColor Gray
        $claudeArgs = @("--allowedTools", $AllowedTools, "--model", $Model, "--output-format", "stream-json", "--include-partial-messages", "--verbose")
    }

    # Stream and parse JSON events in real-time
    $finalSessionId = $null
    $finalResponse = ""
    $currentTool = $null

    # Run claude with prompt from stdin
    $output = Get-Content $tempPromptFile -Raw | claude -p @claudeArgs 2>&1

    # Clean up temp file
    Remove-Item $tempPromptFile -ErrorAction SilentlyContinue

    # Parse each line of JSON
    $output | ForEach-Object {
        if ($_ -is [System.Management.Automation.ErrorRecord]) {
            Write-Host "[ERROR] $($_.Exception.Message)" -ForegroundColor Red
            return
        }
            $line = $_.Trim()
            if ($line -eq "") { return }

            # Debug: Show first 150 chars of each line
            #Write-Host "[DEBUG] $($line.Substring(0, [Math]::Min(150, $line.Length)))..." -ForegroundColor DarkGray

            try {
                $event = $line | ConvertFrom-Json

                # Extract session ID
                if ($event.session_id -and -not $finalSessionId) {
                    $finalSessionId = $event.session_id
                }

                # Handle stream_event - tool use
                if ($event.type -eq "stream_event" -and $event.event.type -eq "content_block_start") {
                    $contentBlock = $event.event.content_block
                    if ($contentBlock.type -eq "tool_use") {
                        $toolName = $contentBlock.name
                        $toolMsg = "  ● $toolName()"
                        Write-Host $toolMsg -ForegroundColor Cyan
                        Add-Content -Path $LogFile -Value $toolMsg
                        $currentTool = $toolName
                    }
                }

                # Handle user message - tool result
                if ($event.type -eq "user") {
                    foreach ($item in $event.message.content) {
                        if ($item.type -eq "tool_result") {
                            $result = $item.content
                            if ($result.Length -gt 150) {
                                $result = $result.Substring(0, 150) + "..."
                            }
                            $resultMsg = "    ⎿ $result"
                            Write-Host $resultMsg -ForegroundColor DarkCyan
                            Add-Content -Path $LogFile -Value $resultMsg
                        }
                    }
                }

                # Accumulate final text from content_block_delta
                if ($event.type -eq "stream_event" -and $event.event.type -eq "content_block_delta") {
                    $delta = $event.event.delta
                    if ($delta.type -eq "text_delta") {
                        $finalResponse += $delta.text
                    }
                }

                # Handle message_done event
                if ($event.type -eq "message_done") {
                    # Final response is complete
                }

            } catch {
                # If JSON parsing fails, it might be plain text - just display it
                Write-Host $line -ForegroundColor Gray
            }
        }

    return @{
        session_id = $finalSessionId
        result = $finalResponse.Trim()
        raw = $finalResponse
    }
}

function Parse-Response {
    param([string]$Text)

    # Match DONE:: anywhere in the text (not just at start)
    if ($Text -match 'DONE::(.*)') {
        return @{ Status = "DONE"; Message = $Matches[1].Trim() }
    }

    # Match TASK:: anywhere in the text (Manager assigning task)
    if ($Text -match 'TASK::(.*)') {
        return @{ Status = "TASK"; Task = $Matches[1].Trim() }
    }

    # Match CONTINUE:: anywhere in the text (Engineer autonomous continuation)
    if ($Text -match 'CONTINUE::(.*)') {
        return @{ Status = "CONTINUE"; Task = $Matches[1].Trim() }
    }

    # No marker found - default to returning to Manager
    return @{ Status = "REVIEW"; Message = $Text }
}

# === MAIN WORKFLOW ===

# Define per-role tool sets
$ManagerTools = "Read,Grep,Glob"
$EngineerTools = "Bash,Edit,Read,Write,Glob,Grep"

Write-Log "=== MANAGER-ENGINEER WORKFLOW ===" -Color Cyan
Write-Log "Goal: $Goal" -Color Yellow
Write-Log "Max Iterations: $MaxIterations" -Color Gray
Write-Log "Log File: $LogFile" -Color Gray
Write-Log "Manager Model: $ManagerModel" -Color Gray
Write-Log "Engineer Model: $EngineerModel" -Color Gray
Write-Log "Manager Tools: $ManagerTools" -Color Gray
Write-Log "Engineer Tools: $EngineerTools" -Color Gray
if ($ResumeSession) {
    Write-Log "Resuming Manager Session: $ResumeSession" -Color Yellow
}
Write-Log ""

# Separate independent sessions
$managerSession = if ($ResumeSession -and $ResumeSession -ne "") { $ResumeSession } else { $null }
$engineerSession = $null
$iteration = 0
$managerMode = $true
$lastEngineerReport = ""

while ($iteration -lt $MaxIterations) {
    $iteration++
    Write-Log "" -Color White
    Write-Log "=== ITERATION $iteration ===" -Color Cyan

    try {
        if ($managerMode) {
            # === MANAGER AGENT ===
            Write-Log "" -Color White
            Write-Log "[MANAGER AGENT]" -Color Magenta

            if (-not $managerSession) {
                Write-Log "[MANAGER] Performing initial codebase analysis..." -Color Magenta
                Write-Log "[MANAGER] Goal: $Goal" -Color Magenta

                $managerPrompt = @"
You are the MANAGER in a two-agent workflow (MANAGER + ENGINEER).

OVERALL GOAL:
implement, validate, deliver and fully test all the updates in C:\PC\Workspace\price-predicter\compass_artifact_wf-1b64d546-5b38-40f5-8ba5-62fa34adbeb5_text_markdown.md.
dont stop until the app has proven to perform much better than before.

ROLES:
- You (MANAGER) do planning, decomposition, evaluation, and prioritization.
- ENGINEER executes tasks and uses tools (Bash, Read, Write, Edit, Write).
- You have read-only tools (Read, Grep, Glob). ENGINEER has write/execute tools.

CRITICAL FIRST STEP - Check if goal is already satisfied:
1. Read the GOAL literally. Is it asking for information you can get with Read/Grep/Glob?
2. If YES: Use your tools to get that information, then return DONE:: with the answer.
3. If NO: The goal requires code changes, execution, or multi-step work. Proceed to task assignment.

Examples:
- "Read line 1 of README.md" → Use Read() yourself, return DONE::Line 1 contains: "# Project Name"
- "Fix the bug in auth.py" → Requires code changes, assign TASK:: to Engineer
- "Add feature X" → Requires code changes, assign TASK:: to Engineer

YOUR JOB (if goal is NOT already satisfied):
1. Analyze what work needs to be done using your read-only tools.
2. Identify the single highest-impact next step toward the GOAL.
3. Express that as a concrete, narrow task for the ENGINEER.

RESPONSE FORMAT (STRICT):
Return ONE line only, in one of these formats:

- If the goal is already satisfied (you got the answer with your tools):
DONE::<the answer or explanation of what you found>

- If more work is needed from the ENGINEER:
TASK::<single specific action for the engineer to perform next>

Rules:
- No text before TASK:: or DONE::.
- No bullet lists, no extra commentary outside that single line.
- Do NOT look for extra work beyond the stated goal.
- Keep tasks narrow enough to be done in one iteration.
"@

                $response = Invoke-Claude -Prompt $managerPrompt -AllowedTools $ManagerTools -Model $ManagerModel
                $managerSession = $response.session_id
                Write-Log "[SESSION] Manager created: $managerSession" -Color Gray
            } else {
                Write-Log "[MANAGER] Reviewing Engineer work and deciding next step..." -Color Magenta

                $evalPrompt = @"
You are the MANAGER in a two-agent workflow.

OVERALL GOAL:
$Goal

ENGINEER'S LATEST REPORT:
$lastEngineerReport

YOUR JOB:
1. Decide whether the latest work materially advanced us toward the GOAL.
2. Decide whether the GOAL is now complete.
3. If not complete, define the next single concrete task for the ENGINEER.

RESPONSE FORMAT (STRICT):
Return EXACTLY ONE line in one of these formats:

- If more work is needed:
TASK::<next specific action for the engineer to perform>

- If the goal is achieved:
DONE::<short summary of what has been achieved and why we can stop>

Rules:
- No text before TASK:: or DONE::.
- No multi-step checklists; the task must be accomplishable in a single iteration.
- Prefer small, safe, incremental tasks over huge rewrites.
"@

                $response = Invoke-Claude -Prompt $evalPrompt -SessionId $managerSession -AllowedTools $ManagerTools -Model $ManagerModel
            }

            $parsed = Parse-Response $response.result
            Write-Log "" -Color White
            Write-Log "[MANAGER DECISION]" -Color Magenta
            Write-Log "$($response.result)" -Color White

            if ($parsed.Status -eq "DONE") {
                Write-Log "" -Color White
                Write-Log "[SUCCESS] WORKFLOW COMPLETE!" -Color Green
                Write-Log "Summary: $($parsed.Message)" -Color Green
                break
            }

            if ($parsed.Status -eq "TASK") {
                Write-Log "" -Color White
                Write-Log "[TASK ASSIGNED TO ENGINEER]" -Color Yellow
                Write-Log "$($parsed.Task)" -Color Yellow
                $currentTask = $parsed.Task
                $managerMode = $false
            } else {
                Write-Log "[WARNING] Manager did not provide clear TASK or DONE marker" -Color Yellow
            }

        } else {
            # === ENGINEER AGENT ===
            Write-Log "" -Color White
            Write-Log "[ENGINEER AGENT]" -Color Cyan
            Write-Log "[ENGINEER] Executing assigned task..." -Color Cyan

            $engPrompt = @"
You are the ENGINEER in a two-agent workflow.

OVERALL GOAL:
$Goal

ASSIGNED TASK:
$currentTask

You operate on the codebase using tools (Read, Grep, Glob, Edit, Write, Bash).

YOUR JOB:
- Understand the task above.
- Investigate the codebase as needed using read-only tools.
- Make minimal, safe edits using Edit/Write to satisfy the task.
- Optionally run tests or scripts via Bash to validate your changes.
- Report back clearly and concisely.

CONSTRAINTS:
- Prefer smallest viable change that satisfies the task.
- Avoid touching more than 3 files in one iteration unless absolutely necessary.
- If the task seems ambiguous or dangerous, be conservative and explain why.

RESPONSE FORMAT (STRICT):
Reply in this exact structure:

SUMMARY:
<2–5 sentences: what you did and why>

CHANGES:
<List the files you inspected and modified. For modified files, describe the changes at a high level and include key code snippets if important.>

NEXT ACTION (choose ONE format):

Option 1 - Continue Autonomously (if next step is obvious):
CONTINUE::<single specific action you will do next>

Use CONTINUE:: when:
- Next step is a clear consequence of current work (e.g., fix code → retrain → validate)
- You have all information needed to proceed
- Low risk, no strategic decisions required
- Examples: "Retrain model X with fixed code", "Run validation script Y", "Fix similar bug in file Z"

Option 2 - Return to Manager (if decision needed):
NEXT_SUGGESTION:
<Describe options or findings that need Manager's strategic decision>

Use NEXT_SUGGESTION when:
- Multiple valid approaches exist (Manager decides priority)
- You discovered unexpected issues (e.g., "Found 3 bugs, which to fix first?")
- Task reveals the goal may be complete (Manager evaluates)
- You need clarification or are blocked

Option 3 - Goal Complete (if work is done):
DONE::<explanation of what was accomplished>

Rules:
- Do not change the section names.
- Do not add extra sections or prose outside these sections.
- Choose exactly ONE of the three NEXT ACTION options above.
"@

            $response = Invoke-Claude -Prompt $engPrompt -SessionId $engineerSession -AllowedTools $EngineerTools -Model $EngineerModel

            if (-not $engineerSession) {
                $engineerSession = $response.session_id
                Write-Log "[SESSION] Engineer created: $engineerSession" -Color Gray
            }

            Write-Log "" -Color White
            Write-Log "[ENGINEER REPORT]" -Color Cyan
            Write-Log "$($response.result)" -Color White
            Write-Log "" -Color White

            $lastEngineerReport = $response.result

            # Parse Engineer's response to check for autonomous continuation
            $engineerParsed = Parse-Response $response.result

            if ($engineerParsed.Status -eq "CONTINUE") {
                # Engineer wants to continue autonomously
                Write-Log "" -Color White
                Write-Log "[ENGINEER CONTINUING AUTONOMOUSLY]" -Color Green
                Write-Log "$($engineerParsed.Task)" -Color Green
                $currentTask = $engineerParsed.Task
                $managerMode = $false  # Stay in Engineer mode
            } elseif ($engineerParsed.Status -eq "DONE") {
                # Engineer reports goal is complete
                Write-Log "" -Color White
                Write-Log "[SUCCESS] ENGINEER REPORTS GOAL COMPLETE!" -Color Green
                Write-Log "Summary: $($engineerParsed.Message)" -Color Green
                break
            } else {
                # Return to Manager for strategic decision
                Write-Log "" -Color White
                Write-Log "[RETURNING TO MANAGER] Engineer requests strategic guidance" -Color Yellow

                # Clear Engineer session to start fresh next time (saves tokens)
                $engineerSession = $null

                $managerMode = $true
            }
        }

    } catch {
        $errMsg = $_.Exception.Message
        $errStack = $_.ScriptStackTrace
        Write-Log "[ERROR] $errMsg" -Color Red
        Write-Log "[ERROR] Stack: $errStack" -Color Red

        # CRITICAL FIX: Poison the report so Manager knows execution failed
        $agentName = if ($managerMode) { "Manager" } else { "Engineer" }
        $lastEngineerReport = "SYSTEM_ERROR: The $agentName execution failed with error: $errMsg`n`nStack trace: $errStack`n`nPlease retry the task or investigate the error before proceeding."

        $managerMode = $true
    }

    if ($iteration -eq $MaxIterations) {
        Write-Log "" -Color White
        Write-Log "[TIMEOUT] Reached max iterations ($MaxIterations)" -Color Red
        Write-Log "Manager session ID: $managerSession" -Color Gray
        Write-Log "Engineer session ID: $engineerSession" -Color Gray
    }
}

Write-Log "" -Color White
Write-Log "=== WORKFLOW COMPLETE ===" -Color Cyan
Write-Log "Total iterations: $iteration" -Color Gray
Write-Log "Manager session ID: $managerSession" -Color Gray
Write-Log "Engineer session ID: $engineerSession" -Color Gray
Write-Log "Full log: $LogFile" -Color Gray
