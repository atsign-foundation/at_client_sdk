Feature: Start-up gates are for tests, and only turn steps off
  A test chooses which post-quantum start-up steps a client runs by naming
  pqStartupGates on its AtClientPreference. App code that names them is
  warned, and naming them never makes a client run a step its posture would
  not run.

  Races, replay, DoS, forgery and impersonation do not arise: the gates only
  turn a client's own start-up steps off, and whoever sets them already builds
  that client's preference and holds its keyfile.

  Scenario: Code outside tests that passes start-up gates is warned
    Given code under another package's lib or bin that passes pqStartupGates to AtClientPreference
    When the package is analyzed
    Then the analyzer reports invalid_use_of_visible_for_testing_member at that argument

  Scenario: Named start-up gates are ignored at a posture that runs no step
    Given an AtClientPreference at the legacy posture whose pqStartupGates leave steps on
    When a client starts with it
    Then it runs no post-quantum start-up step
    And a client whose keyfile raises its posture runs exactly the steps the gates leave on
