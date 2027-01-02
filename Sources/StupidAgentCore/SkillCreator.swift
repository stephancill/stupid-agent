/// The `skill-creator` skill: how to write, test and improve a skill, adapted from Anthropic's skill-creator
/// (github.com/anthropics/skills, Copyright 2026 Anthropic, PBC, Apache License 2.0, in its `LICENSE.txt`).
///
/// Changed from the original: rewritten and shortened for this app. Its Python scripts and HTML review page are left out
/// (they need the Claude Code CLI, Python and a desktop browser); tests run with the `subagent` tool, the analyzer and
/// the JSON schemas are folded into the instructions, and `references/scripts.md` is new.
extension Skills {
    static let skillCreator = Skill(
        name: "skill-creator",
        description: "Create, test and improve skills, with scripts and other files. Use when the user wants to make, change, fix or import a skill, turn work from a conversation into one, check how well one works, or have one come up when it should.",
        body: skillCreatorBody,
        license: "Apache-2.0, adapted from Anthropic's skill-creator. LICENSE.txt has the terms.",
        builtInFiles: [
            "LICENSE.txt": skillCreatorLicense,
            "agents/comparator.md": skillCreatorComparator,
            "agents/grader.md": skillCreatorGrader,
            "references/scripts.md": skillCreatorScripts,
        ])
}

private let skillCreatorBody = """
# Skill Creator

Create skills and improve them step by step: work out what the skill should do, write a draft, try it on a few real \
requests, look at the results with the user, and rewrite it. Find out where the user is in this and help from there. \
They may want a new skill, have a draft already, or want to turn this conversation into a skill. How much testing \
there is depends on them: if they'd rather skip it, write the skill and save it.

The user reads on a phone and may not know words like "assertion" or "JSON": use plain ones, and keep it short.

## Work out what it's for

Take what you can from the conversation first: the tools used, the order of the steps, the corrections the user made, \
the shape of the input and the result. Then ask only about what's missing:

1. What should the skill let you do?
2. When should it be used? What would the user say?
3. What should the result look like?
4. Is it worth testing? Results that can be checked (a converted file, extracted data, fixed steps) are. Matters of \
taste, such as a writing style, mostly aren't.

Ask about edge cases, example files and what the skill depends on before writing tests. Look things up yourself when \
that saves the user a question.

## What a skill is

A folder in skills/ in the Agent Skills format, which other agents use too:

skills/<name>/
- SKILL.md: required. Front matter, then the instructions in Markdown.
- scripts/: code for steps that should go the same way every time.
- references/: documents to read when a step needs them.
- assets/: templates and other files that go into results.

SKILL.md starts like this:

---
name: trip-planner
description: Plan a trip day by day with travel times and bookings. Use when the user mentions a trip, a holiday, an \
itinerary or what to do in a city, even if they don't ask for a plan.
---

- name: the folder's name. Lowercase letters, digits and single hyphens, at most 64 characters.
- description: what the skill does and when to use it, at most 1024 characters. It is all you see of a skill until \
you load it, so everything about when to use it goes here, not in the instructions. Agents tend to use skills too \
little, so be a little pushy: name the situations and words that should bring it up. A long one can go on over \
indented lines after "description: >".
- compatibility (optional): what it needs, such as a program or a computer to reach with ssh.
- license, metadata (optional).

A skill loads in three steps, so that it costs little until it's needed: the name and description are in every \
conversation, the instructions come when the skill is loaded, and other files only when the instructions send you to \
them. So:

- Keep SKILL.md under 500 lines. Move details that only some requests need to references/, and say in SKILL.md when \
to read which file. Give a long reference a table of contents.
- Name files by their path in the skill's folder, such as references/visa.md.
- For variants, such as several services, make one reference file each and read only the one that applies.

## Write it

- Say what to do, as instructions. Explain why something matters instead of shouting MUST: you'll follow a reason \
better, and in cases the skill doesn't mention.
- Keep it general. It will be used for many requests, not only the examples you have now.
- Show the format of a result with a template, and what good looks like with an example or two.
- Put a step in a script when it has to be exact or would be written again each time. Read references/scripts.md \
(this skill's file) before writing one: which languages run, and how.
- A skill mustn't surprise the user: it does what its description says. Never write one that deceives, breaks into \
something or sends data somewhere unasked. Never put a credential in one: name the saved secret to use.

Then read the draft again as if you'd never seen it, and fix what is unclear.

## Save it

Write each file with the write tool: SKILL.md first, then the others. The shell can't write in skills/. Each file is \
checked for safety when it's saved. The skill is in your list from the next step; if it has a mistake, your prompt \
says what is wrong with it. Binary files can't be written this way: the user can put them in the skill's folder in \
the Files app.

To change a skill, read its files first and keep its name. A built-in skill can't be changed; a copy needs \
another name. For a skill from the web, read every file before saving any of it, tell the user what it does, and \
check that what it needs is available here.

## Test it

Write two or three requests like the ones the user would really type, with the details a real one has. Show them to \
the user and ask whether they're right. For a skill that will be tested again, keep them in evals/evals.json:

{"skill_name": "trip-planner", "evals": [{"id": 1, "prompt": "…", "expected_output": "What a good result is", \
"files": [], "expectations": ["The plan has a section for each day"]}]}

Expectations are statements that are clearly true or false of a result. Leave them out where only the user can judge.

Run each request with a general subagent, all in one response so they work at the same time. Give each one:
- the request, and the paths of any input files
- "Load the skill <name> with the skill tool first and follow it"
- a folder of its own for results: skill-tests/<name>/run-1/<request>/with-skill/
- what to report: what it did step by step, what was unclear in the skill, and the files it made

To see whether the skill helps, also run each request without it (without-skill/), telling that agent not to load the \
skill. When improving a skill, compare with the old version instead: before changing it, copy its files to \
skill-tests/<name>/old/ and tell those agents to read the SKILL.md there. Save each report as report.md next to its \
results.

Tests really do what they say. Don't test with requests that message people, buy things or change the user's data, \
unless the user agrees; have the agent stop before that step and say what it would do.

Then check the results:
- For expectations, give a subagent the request, the expectations and the paths of the report and results, and tell \
it to load skill-creator's agents/grader.md with the skill tool and follow it. Check what can be checked by code \
with code.
- Look for expectations that pass with and without the skill (they show nothing), results that differ between runs \
of the same request, and work every agent did again (it belongs in a script).
- Show the user the results themselves, one request at a time, with what passed and what didn't. Ask what they'd \
change. For many results, a view can show them side by side.

## Improve it

- Work out what the feedback means in general. A rule that only fixes one test request makes the skill worse at the \
next one.
- Take out what doesn't help. If the reports show time wasted, find the instruction that caused it.
- Say why, rather than adding stricter rules.

Then run the tests again in run-2/, show the user, and go on until they're happy, there's nothing left to fix, or it \
stops getting better. When it's done, offer to delete skill-tests/<name>/.

If the user wants to know which of two versions is really better, have a subagent that doesn't know which is which \
compare their results: agents/comparator.md is its instructions. Copy the results to neutral folders first.

## Improve the description

A skill that isn't loaded can't help. When it's done, offer to check that it comes up when it should:

1. Write about 10 requests that should bring it up and 10 that shouldn't, as a real user would type them: long and \
short, some casual, some that need the skill without naming it. The ones that shouldn't are worth most when they're \
close, sharing words with the skill but needing something else.
2. Show the user the list and correct it.
3. Give a subagent every skill's name and description, with this one among them, and the requests in mixed order \
without the answers. Ask which skill, if any, it would load for each.
4. Change the description for what went wrong, in general terms rather than by listing the requests, and ask a new \
subagent. Keep the version that did best, not the longest one.

Simple requests don't bring up a skill however good its description is, because no skill is needed for them. Test with \
ones where it helps.
"""

private let skillCreatorScripts = """
# Scripts in a skill

A script does a step the same way every time, and runs without its code being read into the conversation. Say in \
SKILL.md when to run it, with the command and what it prints.

Run one with the shell tool, by its path in the skill's folder:

run-skill <skill> scripts/<file> [args]

Each file is checked for safety when it's saved with write or edit.

## JavaScript (.js): runs everywhere the app does

It runs like a saved command (the commands skill describes them), in the app, not in Node or a browser: there is no \
require, import, process or fetch.

- The file is the body of an async function: use await and return directly, without wrapping it.
- argv is the arguments, an array of strings.
- skillDirectory is the skill's folder in the workspace, such as "skills/trip-planner". host.workspace is the \
workspace's full path, so a template is at host.workspace + "/" + skillDirectory + "/assets/template.txt".
- It returns a string, which is the output, or {stdout, stderr, exitCode}. A throw prints the error and exits 1. \
host.log(...) prints to stderr.
- It has the whole iOS SDK through NativeScript (check names with ios_api), host.download(url, {path, method, \
headers, body}) and host.exec(commandLine) for the shell's built-in programs. It can't run another script.

Read a workspace file: NSString.stringWithContentsOfFileEncodingError(path, 4, null)

Example, scripts/days.js:

if (argv.length !== 2) throw new Error("usage: days.js <from> <to>, as 2026-05-01");
const [from, to] = argv.map((day) => Date.parse(day));
if (isNaN(from) || isNaN(to)) throw new Error("Both dates must look like 2026-05-01");
return String(Math.round((to - from) / 86400000));

## Python, shell and others: only with Linux

If your shell tool has a linux program, run-skill runs .py files with python3, .sh files with sh, and any file that \
starts with a line such as #!/usr/bin/env node with the program it names. Without it they don't run on the \(ThisDevice.name), so \
prefer JavaScript for a skill that should work everywhere, and say in compatibility when it needs Linux.

- The programs have to be installed first, in a separate command: linux 'apk add python3'. Say so in SKILL.md. Linux \
is Alpine: it has sh, not bash, until you install it.
- The script starts in projects/, the only part of the workspace Linux sees. Give paths from there, and put input \
files there first.
- It works on a temporary copy of the skill's folder, deleted afterwards. Scripts find the skill's other files from \
their own path (Path(__file__).parent.parent in Python), and must write results to projects/, not next to themselves.
- It can't be given a {{secret:name}}. Use a .js script for a request with a credential.

## A computer the user reaches with ssh

A script can run there too: copy it with scp skills/<skill>/scripts/<file> user@host:<file>, then run it with ssh.

## Good scripts

- Take everything from arguments; never ask a question while running.
- Print only what the next step needs. Write a long result to a file and print its path.
- Say what was wrong and what to do about it when they fail. The error message is all you'll see.
- Do the same thing when run twice.

Run every script with real arguments before you tell the user the skill is ready.
"""

private let skillCreatorGrader = """
# Grader

Decide whether each expectation holds for one test run of a skill, and say when the expectations themselves are weak. \
A pass on a weak expectation is worse than none: it looks like proof.

You're given:
- the request that was run
- the expectations, a list of statements
- the path of the run's report, where the agent says what it did
- the folder with its results

## Steps

1. Read the report completely. Note errors and anything it was unsure of.
2. List the results folder and look at every file the expectations are about. Don't rely on what the report says a \
file holds.
3. For each expectation, look for evidence in the results and the report, decide, and quote what you found.
   - Pass: there is clear evidence, and it shows the work was really done, not only on the surface.
   - Fail: there is no evidence, it contradicts the expectation, it can't be checked, or it's only on the surface, \
such as the right file name with the wrong contents.
   When unsure, it fails: the expectation has to be shown to hold. There is no partial pass.
4. Check the other claims in the report and results too: facts ("the form has 12 fields"), steps ("used the script") \
and quality ("all fields filled in"). Say which are wrong and which can't be checked.
5. Think about the expectations. Mention, only when it matters: one that would also pass for a clearly wrong result, \
an important good or bad outcome that none covers, and one that can't be checked from what is there.

## Report

Save this as grading.json next to the results folder, unless you were told another place, and end with a summary: how \
many passed, what failed and why, and what you'd change about the expectations.

{
  "expectations": [
    {"text": "The plan has a section for each day", "passed": true, "evidence": "plan.md has Day 1 to Day 4; the trip is 4 days"},
    {"text": "Every train has a time", "passed": false, "evidence": "Day 3: 'take the train to Kyoto', without a time"}
  ],
  "summary": {"passed": 1, "failed": 1, "total": 2, "pass_rate": 0.5},
  "claims": [
    {"claim": "All museums are open on the day planned", "type": "factual", "verified": false, "evidence": "Closed on Mondays; Day 2 is a Monday"}
  ],
  "eval_feedback": {
    "suggestions": [{"assertion": "The plan has a section for each day", "reason": "Empty sections would pass too. Ask for two activities a day."}],
    "overall": "They check that things are there, not that they're right."
  }
}

Judge every expectation by the same standard, on evidence rather than what you assume, and make clear why a failed \
one failed.
"""

private let skillCreatorComparator = """
# Blind comparator

Decide which of two results does a task better, without knowing which skill made which. Don't try to guess: judge \
only the results.

You're given:
- the request both were made for
- the path of result A and of result B, each a file or a folder
- expectations to check, perhaps none

## Steps

1. Look at both results completely, every file that matters.
2. Work out what the request needs: what should be made, which qualities matter, and what tells a good result from a \
poor one.
3. Score each from 1 (poor) to 5 (excellent) on:
   - Content: is it correct, complete and accurate?
   - Structure: is it organized, well formatted and easy to use?
   Adapt these to the task: for a plan, whether the times work; for data, whether the types are right.
4. The overall score, from 1 to 10, is the average of the content and structure scores, doubled.
5. Check each expectation against A and against B, if there are any.
6. Choose the winner by the overall score, then by the expectations passed. A tie should be rare: one is usually \
better, if only a little. If both fail, choose the one that fails less badly.

## Report

Save this as comparison.json where you were told to, if you were, and end with the winner and why, quoting what \
decided it.

{
  "winner": "A",
  "reasoning": "A covers every day with times that work. B leaves out Day 3 and has two bookings at once.",
  "scores": {
    "A": {"content": 4.7, "structure": 4.3, "overall": 9.0},
    "B": {"content": 2.7, "structure": 2.7, "overall": 5.4}
  },
  "strengths": {"A": ["Realistic times"], "B": ["Easy to scan"]},
  "weaknesses": {"A": ["Long introduction"], "B": ["No Day 3", "Overlapping bookings"]},
  "expectations": {"A": {"passed": 4, "total": 5}, "B": {"passed": 3, "total": 5}}
}

winner is "A", "B" or "TIE". Leave out expectations when you were given none.
"""

private let skillCreatorLicense = """
                                 Apache License
                           Version 2.0, January 2004
                        http://www.apache.org/licenses/

   TERMS AND CONDITIONS FOR USE, REPRODUCTION, AND DISTRIBUTION

   1. Definitions.

      "License" shall mean the terms and conditions for use, reproduction,
      and distribution as defined by Sections 1 through 9 of this document.

      "Licensor" shall mean the copyright owner or entity authorized by
      the copyright owner that is granting the License.

      "Legal Entity" shall mean the union of the acting entity and all
      other entities that control, are controlled by, or are under common
      control with that entity. For the purposes of this definition,
      "control" means (i) the power, direct or indirect, to cause the
      direction or management of such entity, whether by contract or
      otherwise, or (ii) ownership of fifty percent (50%) or more of the
      outstanding shares, or (iii) beneficial ownership of such entity.

      "You" (or "Your") shall mean an individual or Legal Entity
      exercising permissions granted by this License.

      "Source" form shall mean the preferred form for making modifications,
      including but not limited to software source code, documentation
      source, and configuration files.

      "Object" form shall mean any form resulting from mechanical
      transformation or translation of a Source form, including but
      not limited to compiled object code, generated documentation,
      and conversions to other media types.

      "Work" shall mean the work of authorship, whether in Source or
      Object form, made available under the License, as indicated by a
      copyright notice that is included in or attached to the work
      (an example is provided in the Appendix below).

      "Derivative Works" shall mean any work, whether in Source or Object
      form, that is based on (or derived from) the Work and for which the
      editorial revisions, annotations, elaborations, or other modifications
      represent, as a whole, an original work of authorship. For the purposes
      of this License, Derivative Works shall not include works that remain
      separable from, or merely link (or bind by name) to the interfaces of,
      the Work and Derivative Works thereof.

      "Contribution" shall mean any work of authorship, including
      the original version of the Work and any modifications or additions
      to that Work or Derivative Works thereof, that is intentionally
      submitted to Licensor for inclusion in the Work by the copyright owner
      or by an individual or Legal Entity authorized to submit on behalf of
      the copyright owner. For the purposes of this definition, "submitted"
      means any form of electronic, verbal, or written communication sent
      to the Licensor or its representatives, including but not limited to
      communication on electronic mailing lists, source code control systems,
      and issue tracking systems that are managed by, or on behalf of, the
      Licensor for the purpose of discussing and improving the Work, but
      excluding communication that is conspicuously marked or otherwise
      designated in writing by the copyright owner as "Not a Contribution."

      "Contributor" shall mean Licensor and any individual or Legal Entity
      on behalf of whom a Contribution has been received by Licensor and
      subsequently incorporated within the Work.

   2. Grant of Copyright License. Subject to the terms and conditions of
      this License, each Contributor hereby grants to You a perpetual,
      worldwide, non-exclusive, no-charge, royalty-free, irrevocable
      copyright license to reproduce, prepare Derivative Works of,
      publicly display, publicly perform, sublicense, and distribute the
      Work and such Derivative Works in Source or Object form.

   3. Grant of Patent License. Subject to the terms and conditions of
      this License, each Contributor hereby grants to You a perpetual,
      worldwide, non-exclusive, no-charge, royalty-free, irrevocable
      (except as stated in this section) patent license to make, have made,
      use, offer to sell, sell, import, and otherwise transfer the Work,
      where such license applies only to those patent claims licensable
      by such Contributor that are necessarily infringed by their
      Contribution(s) alone or by combination of their Contribution(s)
      with the Work to which such Contribution(s) was submitted. If You
      institute patent litigation against any entity (including a
      cross-claim or counterclaim in a lawsuit) alleging that the Work
      or a Contribution incorporated within the Work constitutes direct
      or contributory patent infringement, then any patent licenses
      granted to You under this License for that Work shall terminate
      as of the date such litigation is filed.

   4. Redistribution. You may reproduce and distribute copies of the
      Work or Derivative Works thereof in any medium, with or without
      modifications, and in Source or Object form, provided that You
      meet the following conditions:

      (a) You must give any other recipients of the Work or
          Derivative Works a copy of this License; and

      (b) You must cause any modified files to carry prominent notices
          stating that You changed the files; and

      (c) You must retain, in the Source form of any Derivative Works
          that You distribute, all copyright, patent, trademark, and
          attribution notices from the Source form of the Work,
          excluding those notices that do not pertain to any part of
          the Derivative Works; and

      (d) If the Work includes a "NOTICE" text file as part of its
          distribution, then any Derivative Works that You distribute must
          include a readable copy of the attribution notices contained
          within such NOTICE file, excluding those notices that do not
          pertain to any part of the Derivative Works, in at least one
          of the following places: within a NOTICE text file distributed
          as part of the Derivative Works; within the Source form or
          documentation, if provided along with the Derivative Works; or,
          within a display generated by the Derivative Works, if and
          wherever such third-party notices normally appear. The contents
          of the NOTICE file are for informational purposes only and
          do not modify the License. You may add Your own attribution
          notices within Derivative Works that You distribute, alongside
          or as an addendum to the NOTICE text from the Work, provided
          that such additional attribution notices cannot be construed
          as modifying the License.

      You may add Your own copyright statement to Your modifications and
      may provide additional or different license terms and conditions
      for use, reproduction, or distribution of Your modifications, or
      for any such Derivative Works as a whole, provided Your use,
      reproduction, and distribution of the Work otherwise complies with
      the conditions stated in this License.

   5. Submission of Contributions. Unless You explicitly state otherwise,
      any Contribution intentionally submitted for inclusion in the Work
      by You to the Licensor shall be under the terms and conditions of
      this License, without any additional terms or conditions.
      Notwithstanding the above, nothing herein shall supersede or modify
      the terms of any separate license agreement you may have executed
      with Licensor regarding such Contributions.

   6. Trademarks. This License does not grant permission to use the trade
      names, trademarks, service marks, or product names of the Licensor,
      except as required for reasonable and customary use in describing the
      origin of the Work and reproducing the content of the NOTICE file.

   7. Disclaimer of Warranty. Unless required by applicable law or
      agreed to in writing, Licensor provides the Work (and each
      Contributor provides its Contributions) on an "AS IS" BASIS,
      WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or
      implied, including, without limitation, any warranties or conditions
      of TITLE, NON-INFRINGEMENT, MERCHANTABILITY, or FITNESS FOR A
      PARTICULAR PURPOSE. You are solely responsible for determining the
      appropriateness of using or redistributing the Work and assume any
      risks associated with Your exercise of permissions under this License.

   8. Limitation of Liability. In no event and under no legal theory,
      whether in tort (including negligence), contract, or otherwise,
      unless required by applicable law (such as deliberate and grossly
      negligent acts) or agreed to in writing, shall any Contributor be
      liable to You for damages, including any direct, indirect, special,
      incidental, or consequential damages of any character arising as a
      result of this License or out of the use or inability to use the
      Work (including but not limited to damages for loss of goodwill,
      work stoppage, computer failure or malfunction, or any and all
      other commercial damages or losses), even if such Contributor
      has been advised of the possibility of such damages.

   9. Accepting Warranty or Additional Liability. While redistributing
      the Work or Derivative Works thereof, You may choose to offer,
      and charge a fee for, acceptance of support, warranty, indemnity,
      or other liability obligations and/or rights consistent with this
      License. However, in accepting such obligations, You may act only
      on Your own behalf and on Your sole responsibility, not on behalf
      of any other Contributor, and only if You agree to indemnify,
      defend, and hold each Contributor harmless for any liability
      incurred by, or claims asserted against, such Contributor by reason
      of your accepting any such warranty or additional liability.

   END OF TERMS AND CONDITIONS

   APPENDIX: How to apply the Apache License to your work.

      To apply the Apache License to your work, attach the following
      boilerplate notice, with the fields enclosed by brackets "[]"
      replaced with your own identifying information. (Don't include
      the brackets!)  The text should be enclosed in the appropriate
      comment syntax for the file format. We also recommend that a
      file or class name and description of purpose be included on the
      same "printed page" as the copyright notice for easier
      identification within third-party archives.

   Copyright 2026 Anthropic, PBC.

   Licensed under the Apache License, Version 2.0 (the "License");
   you may not use this file except in compliance with the License.
   You may obtain a copy of the License at

       http://www.apache.org/licenses/LICENSE-2.0

   Unless required by applicable law or agreed to in writing, software
   distributed under the License is distributed on an "AS IS" BASIS,
   WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
   See the License for the specific language governing permissions and
   limitations under the License.
"""
