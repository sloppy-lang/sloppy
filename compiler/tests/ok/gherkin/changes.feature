Feature: Changes
  A table into a `changes` type sets what it has a value for and keeps the rest.

  Background:
    Given an order

  Scenario: Fields inside records
    When the order changes
      | address.city          | Bergen |
      | address.street.number | 12     |
    Then the order's city is Bergen
    And the order's street is Main 12

  Scenario: What's empty is kept
    When the order changes
      | note                  | rush |
      | nickname              |      |
      | address.city          |      |
      | address.street.number |      |
    Then the order's note is rush
    And the order's city is Oslo
    And the order's street is Main 1
    And the order has no nickname

  Scenario: Merging into a home that isn't there makes one
    When the order changes
      | home.city | Bergen |
      | home.zip  | 5003   |
    Then the order's home is in Bergen

  Scenario: Merging into a home that's there changes only what's set
    Given the order has a home in Tromsø
    When the order changes
      | home.city | Bodø |
    Then the order's home is in Bodø

  Scenario: Clearing a home
    Given the order has a home in Tromsø
    When the order changes
      | home | ${None} |
    Then the order has no home

  Scenario: An optional value set to none
    Given the order is nicknamed 'Big one'
    When the order changes
      | nickname | ${None} |
    Then the order has no nickname

  Scenario: A list is set whole
    When the order changes
      | items[0].sku      | apple |
      | items[0].quantity | 2     |
      | items[1].sku      | pear  |
    Then the order has 3 items

  Scenario: A change in each row
    When these changes are made in turn
      | note  | address.city | home.city | home.zip | nickname |
      | first | Bergen       |           |          | Rush     |
      | ${""} |              | Bodø      | 8006     | ${None}  |
    Then the order's city is Bergen
    And the order's home is in Bodø
    And the order's note is ${""}
    And the order has no nickname
