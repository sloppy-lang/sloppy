Feature: Shop
  Each scenario starts from its own copy of the same seeded database, so what one inserts no other sees, and ids start where the copy's do.

  Background:
    Given the shop has its customers

  Scenario: Orders from a table
    Given these orders
      | customer | sku   | quantity |
      | 1        | apple | 3        |
      | 2        | pear  |          |
    Then there are 2 orders
    And the last order is number 2
    And Ada has ordered 3 in all

  Scenario: One order
    When Grace orders 5 of plum
    Then there are 1 orders
    And the last order is number 1
    And Ada has ordered 0 in all

  Scenario: A new customer
    When Linus joins as customer 3
    Then there are 0 orders

  Scenario: Another new customer
    When Ken joins as customer 3
    And Ken orders 2 of fig
    Then Ken has ordered 2 in all

  Scenario Outline: Many
    When Ada orders <n> of apple
    Then there are 1 orders
    And Ada has ordered <n> in all

    Examples:
      | n  |
      | 1  |
      | 12 |
