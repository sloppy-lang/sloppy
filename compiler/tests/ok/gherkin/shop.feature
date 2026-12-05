# What a shopper puts in a cart.
@cart
Feature: Shop
  A cart counts what's in it.

  Background:
    Given an empty cart

  Scenario: Apples and a pear
    When I add 3 of apple
    And I add a green pear
    And I reserve 2 apples
    Then the cart holds 6 items

  Scenario: Quoted values
    When I add 2 of "pack of six"
    Then the cart holds 2 items
    When I label "apple as pear" as 'fruit'
    Then the customer is called "apple as pear/fruit"
    When I label "a \"b\"" as 'it\'s \\ ok'
    Then the customer is called 'a "b"/it\'s \ ok'
    When I label plain as text
    Then the customer is called plain/text

  Scenario: A table of lines
    Given these lines
      | sku   | quantity | color        |
      | apple | 2        | Green        |
      | pear  |          | ${Color.Red} |
      | a\|b  | 1        | red          |
    And the customer is
      | name         | Ada     |
      | age          | 36      |
      | address.city | Oslo    |
      | address.zip  | ${None} |
    And the customer is renamed
      | name | Grace |
    And a customer aged 18
    Then the cart holds 4 items
    * the customer is called "Grace"
    But the receipt says
      """
      4 items
      """

  Scenario Outline: Many of one
    When I add <n> of <sku>
    Then the cart holds <n> items
    And the receipt says
      """
      <n> items of <sku>
      """

    @small
    Examples: small
      | n | sku   |
      | 1 | apple |
      | 5 | pear  |

  # Bound and checked as any other, and said to be skipped when the tests run.
  @skip
  Scenario: Not built yet
    When I add 3 of apple
    Then the cart holds 3 items
