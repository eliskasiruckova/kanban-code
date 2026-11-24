Feature: Idle cards rest
  As a developer with many cards
  I want an idle card's Claude to stop on its own and start again when I use the card
  So that dozens of cards cost memory only while they work, like saved chats

  # A resting card keeps its conversation, context use, branch and diffs on
  # screen: they come from the transcript, the statusline file and the
  # worktree, not the process. Rush cards and machine cards rest their own
  # way (rush between turns, the machine watchdog), so only local tmux cards
  # rest here. Settings > General > Idle Cards holds both limits.

  Background:
    Given "Rest idle cards after" is 30 minutes
    And "Stop forgotten dev servers and terminals after" is 24 hours

  Scenario: A card that finished its turn rests
    Given a card whose Claude finished its turn 30 minutes ago
    And nobody typed in its terminals since
    When the idle monitor runs
    Then the card's Claude tmux session ends
    And its extra terminals keep running
    And the card shows "Resting" and stays in its column

  Scenario: Nothing that would lose work rests
    Given a card idle for an hour
    When any of these holds:
      | a question, plan or permission prompt waits on the user |
      | Claude is working, or a Task subagent of it runs         |
      | a child card of it is working                            |
      | a background task Claude started has not finished        |
      | an automatic prompt waits in its queue                   |
      | the card is open in front of the user                    |
      | the card is marked Keep Running                          |
    Then the card does not rest

  Scenario: A message wakes a resting card
    Given a resting card
    When I send it a message from the chat bar, the phone, "kanban send" or a channel
    Then its Claude resumes from the transcript with no dialog
    And the message is sent once Claude is ready
    And two quick messages wake it once

  Scenario: Continue wakes a resting card
    Given a resting card is open
    When I click "Continue" or press Cmd+Enter
    Then its Claude resumes from the transcript with no dialog

  Scenario: A resting card comes back as it was
    Given a card switched to Accept edits with Shift+Tab and to another model with /model
    When it rests and wakes
    Then it starts in Accept edits with that model

  Scenario: A forgotten card stops what it started
    Given a card nobody used for 24 hours: no hook event, transcript write, keypress, attach or message
    And Claude started a dev server in the background, and an extra terminal runs a test watcher
    When the idle monitor runs
    Then the card rests and its extra terminals end
    And the programs under them get SIGTERM, then SIGKILL after 10 seconds
    And a notification names what stopped, also shown on the card

  Scenario: A dev server's output is not use
    Given an extra terminal whose dev server prints a log line every minute
    And nobody typed in it or attached to it for 24 hours
    Then the card counts as unused

  Scenario: Resuming does not end the card's extra terminals
    Given a card with extra terminals named "claude-<sid8>-sh1"
    When the card resumes
    Then only its Claude session is replaced
