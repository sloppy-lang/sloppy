Feature: Lending
  Background:
    Given a shelf with these books
      | title   | year |
      | Emma    | 1815 |
      | Dune    | 1965 |
      | Beowulf |      |

  Scenario: A book goes out
    When a reader borrows Emma
    Then the shelf has 2 left

  Scenario: Only one copy
    When a reader borrows Dune
    Then borrowing Dune fails
    And the shelf has 2 left

  Scenario Outline: Not on the shelf
    Then borrowing <title> fails

    Examples:
      | title   |
      | Ulysses |
      | Hamlet  |
