Feature: RegistrarAdminService.resetAtsign asks the registrar to reset an Atsign with the super API key
  resetAtsign sends POST /api/app/v4/reset-atsign/ with the body
  {"atSign": "<name without the @>"} and the super API key as its
  Authorization header. The registrar deletes the Atsign's data on its
  atServer, its keys with it, and the Atsign has to be activated again. The
  call returns when the registrar answers 200 with status "success", and
  throws a RegistrarException otherwise.

  Versions: new in at_auth 4.1.0; no earlier version can reset an Atsign.
  It shares every guard of the other RegistrarAdminService calls: https only,
  no redirects, one requestTimeout for the send and the body read, and a
  64 KiB cap on the body. It is on RegistrarAdminService only, never on
  RegistrarService, so the super API key stays out of client apps.

  Races: two resets of one Atsign each reach the registrar; the service
  holds no state between calls, so ordering them is the caller's job.
  Replay: the request carries no nonce, so anyone who captures it with the
  key can send it again; https and the refused redirect keep the key on the
  wire to the configured host only. Denial of service: one request per
  call, bounded by requestTimeout and the size cap. Forgery and
  impersonation: the super API key is the only authority; a refused key is
  reported as an authentication failure and never as a network one, and the
  key is never put into an exception message or a URL. A failure other than
  an authentication failure or a registrar-reported error may still have
  reset the Atsign.

  Scenario: A reset sends the Atsign without its @ to reset-atsign over https with the super API key
    # packages/at_auth/test/registrar_test.dart
    Given a RegistrarAdminService for my.registrar.example with a super API key
    When @alice is reset
    Then one POST is sent to https://my.registrar.example/api/app/v4/reset-atsign/
    And its body is {"atSign":"alice"}
    And its Authorization header is the super API key

  Scenario: A reset the registrar reports as a success completes
    # packages/at_auth/test/registrar_test.dart
    Given the registrar answers 200 with {"status":"success","message":"Updated  Successfully","data":{}}
    When @alice is reset
    Then it completes without an error

  Scenario: A reset the registrar reports as an error throws a registrar error
    # packages/at_auth/test/registrar_test.dart
    Given the registrar answers 200 with {"status":"error","message":"Oops, atSign is required."}
    When @alice is reset
    Then it throws a RegistrarException with reason registrarError

  Scenario: A reset answered with a body that is not JSON throws a malformed response
    # packages/at_auth/test/registrar_test.dart
    Given the registrar answers 200 with a body that is not JSON
    When @alice is reset
    Then it throws a RegistrarException with reason malformedResponse

  Scenario: A reset answered with a status other than success or error throws a malformed response
    # packages/at_auth/test/registrar_test.dart
    Given the registrar answers 200 with {"status":"pending"}
    When @alice is reset
    Then it throws a RegistrarException with reason malformedResponse

  Scenario: A reset answered with a non-200 status throws an unexpected status
    # packages/at_auth/test/registrar_test.dart
    Given the registrar answers 500
    When @alice is reset
    Then it throws a RegistrarException with reason unexpectedStatus and status code 500

  @impersonation
  Scenario: A reset with a refused super API key throws an authentication failure
    # packages/at_auth/test/registrar_test.dart
    Given the registrar answers 401
    When @alice is reset
    Then it throws a RegistrarException with reason authentication
    And its message does not carry the super API key

  @forgery
  Scenario: A reset answered with a redirect does not follow it
    # packages/at_auth/test/registrar_test.dart
    Given the registrar answers 302 to another host
    When @alice is reset
    Then no request is sent to the other host
    And it throws a RegistrarException with reason unexpectedStatus

  @dos
  Scenario: A reset the registrar does not answer within requestTimeout throws a timeout
    # packages/at_auth/test/registrar_test.dart
    Given the registrar does not answer within requestTimeout
    When @alice is reset
    Then it throws a RegistrarException with reason timeout

  @dos
  Scenario: A reset answered with a body over 64 KiB throws a response too large
    # packages/at_auth/test/registrar_test.dart
    Given the registrar answers 200 with a body over 64 KiB
    When @alice is reset
    Then it throws a RegistrarException with reason responseTooLarge
