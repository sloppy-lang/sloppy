Feature: Names

  Scenario: Shoppers named by the lines that make them
    Given an empty cart
    And a shopper Alice with 30 to spend
    And a shopper Bob with 10 to spend
    When Alice checks out
    Then the customer is called ${Alice.name}

  Scenario: A field after a dot is the field, whatever the scenario has named
    Given an empty cart
    And a shopper name with 5 to spend
    When name checks out
    Then the customer is called ${name.name}

  Scenario: A name of the program's own that's what a line's name is underneath is the program's
    Given an empty cart
    And a shopper Alice with 30 to spend
    When Alice checks out
    Then the customer is called someone
    And the program's own shopper is called ${__named_Alice.name}

  Scenario: An address with nothing in it is none
    Given the customer is
      | name         | Ada |
      | age          | 40  |
      | address.city |     |
      | address.zip  |     |
    Then the customer is called Ada
