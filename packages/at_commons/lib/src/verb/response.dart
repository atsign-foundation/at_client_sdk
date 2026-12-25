import 'package:at_commons/at_commons.dart';

class Response {
  String? data;
  String? type;
  bool isError = false;
  String? errorMessage;
  String? errorCode;
  AtException? atException;
  @Deprecated('atServers no longer support the stream verb; removed in 6.0.0')
  bool isStream = false;

  Response();

  Response.factory(this.data, this.errorCode, this.errorMessage);

  /// Reads a reply from its decoded [json], an error when it has an
  /// `error_code`.
  factory Response.fromJson(dynamic json) {
    return Response.factory(json['data'] as String?,
        json['error_code'] as String?, json['error_message'] as String?)
      ..isError = json['error_code'] != null;
  }

  Map toJson() {
    var jsonMap = {};
    if (data != null) {
      jsonMap['data'] = data;
    }
    if (errorCode != null) {
      jsonMap['error_code'] = errorCode;
    }
    if (errorMessage != null) {
      jsonMap['error_message'] = errorMessage;
    }
    return jsonMap;
  }

  @override
  String toString() {
    return 'Response{_data: $data, _type: $type, _isError: $isError, _errorMessage: $errorMessage}';
  }
}
