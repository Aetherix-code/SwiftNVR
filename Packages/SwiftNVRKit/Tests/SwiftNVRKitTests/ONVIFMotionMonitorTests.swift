import Foundation
import Testing
@testable import SwiftNVRKit

@Suite("ONVIF motion trigger")
struct ONVIFMotionMonitorTests {
    @Test("finds the events service URL in GetServices response")
    func parsesEventServiceURL() {
        let xml = """
        <SOAP-ENV:Envelope xmlns:SOAP-ENV="http://www.w3.org/2003/05/soap-envelope" xmlns:tds="http://www.onvif.org/ver10/device/wsdl">
          <SOAP-ENV:Body><tds:GetServicesResponse>
            <tds:Service>
              <tds:Namespace>http://www.onvif.org/ver10/media/wsdl</tds:Namespace>
              <tds:XAddr>http://192.168.0.169:8000/onvif/media_service</tds:XAddr>
            </tds:Service>
            <tds:Service>
              <tds:Namespace>http://www.onvif.org/ver10/events/wsdl</tds:Namespace>
              <tds:XAddr>http://192.168.0.169:8000/onvif/event_service</tds:XAddr>
            </tds:Service>
          </tds:GetServicesResponse></SOAP-ENV:Body>
        </SOAP-ENV:Envelope>
        """
        #expect(ONVIFSOAPParser.eventServiceXAddr(in: xml) == "http://192.168.0.169:8000/onvif/event_service")
    }

    @Test("extracts and decodes the PullPoint subscription address")
    func parsesSubscriptionAddress() {
        let xml = """
        <SOAP-ENV:Envelope xmlns:SOAP-ENV="http://www.w3.org/2003/05/soap-envelope" xmlns:tev="http://www.onvif.org/ver10/events/wsdl" xmlns:wsa="http://www.w3.org/2005/08/addressing">
          <SOAP-ENV:Body><tev:CreatePullPointSubscriptionResponse>
            <tev:SubscriptionReference>
              <wsa:Address>http://192.168.0.169:8000/onvif/PullSubManager?Idx=123&amp;Token=abc</wsa:Address>
            </tev:SubscriptionReference>
          </tev:CreatePullPointSubscriptionResponse></SOAP-ENV:Body>
        </SOAP-ENV:Envelope>
        """
        #expect(ONVIFSOAPParser.subscriptionAddress(in: xml) == "http://192.168.0.169:8000/onvif/PullSubManager?Idx=123&Token=abc")
    }

    @Test("parses motion notifications and ignores non-motion detector topics")
    func parsesMotionNotifications() {
        let xml = """
        <SOAP-ENV:Envelope xmlns:SOAP-ENV="http://www.w3.org/2003/05/soap-envelope" xmlns:tev="http://www.onvif.org/ver10/events/wsdl" xmlns:wsnt="http://docs.oasis-open.org/wsn/b-2" xmlns:tt="http://www.onvif.org/ver10/schema">
          <SOAP-ENV:Body><tev:PullMessagesResponse>
            <wsnt:NotificationMessage>
              <wsnt:Topic>tns1:RuleEngine/MyRuleDetector/FaceDetect</wsnt:Topic>
              <wsnt:Message><tt:Message><tt:Data><tt:SimpleItem Name="State" Value="true"/></tt:Data></tt:Message></wsnt:Message>
            </wsnt:NotificationMessage>
            <wsnt:NotificationMessage>
              <wsnt:Topic>tns1:RuleEngine/CellMotionDetector/Motion</wsnt:Topic>
              <wsnt:Message><tt:Message><tt:Data>
                <tt:SimpleItem Name="VideoSourceConfigurationToken" Value="000"/>
                <tt:SimpleItem Name="IsMotion" Value="true"/>
              </tt:Data></tt:Message></wsnt:Message>
            </wsnt:NotificationMessage>
            <wsnt:NotificationMessage>
              <wsnt:Topic>tns1:VideoSource/MotionAlarm</wsnt:Topic>
              <wsnt:Message><tt:Message><tt:Data><tt:SimpleItem Name="State" Value="false"/></tt:Data></tt:Message></wsnt:Message>
            </wsnt:NotificationMessage>
          </tev:PullMessagesResponse></SOAP-ENV:Body>
        </SOAP-ENV:Envelope>
        """
        let states = ONVIFSOAPParser.parseMotionStates(from: Data(xml.utf8))
        #expect(states == [true, false])
    }
}
