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

    @Test("parses motion and camera detection notifications")
    func parsesMotionNotifications() {
        let xml = """
        <SOAP-ENV:Envelope xmlns:SOAP-ENV="http://www.w3.org/2003/05/soap-envelope" xmlns:tev="http://www.onvif.org/ver10/events/wsdl" xmlns:wsnt="http://docs.oasis-open.org/wsn/b-2" xmlns:tt="http://www.onvif.org/ver10/schema">
          <SOAP-ENV:Body><tev:PullMessagesResponse>
            <wsnt:NotificationMessage>
              <wsnt:Topic>tns1:RuleEngine/TamperDetector/Tamper</wsnt:Topic>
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

    @Test("parses Tapo PullMessages notifications and their state transitions")
    func parsesTapoNotifications() {
        let xml = """
        <SOAP-ENV:Envelope xmlns:SOAP-ENV="http://www.w3.org/2003/05/soap-envelope" xmlns:tev="http://www.onvif.org/ver10/events/wsdl" xmlns:wsnt="http://docs.oasis-open.org/wsn/b-2" xmlns:tt="http://www.onvif.org/ver10/schema">
          <SOAP-ENV:Body><tev:PullMessagesResponse>
            <wsnt:NotificationMessage>
              <wsnt:SubscriptionReference><wsa5:Address xmlns:wsa5="http://www.w3.org/2005/08/addressing"></wsa5:Address></wsnt:SubscriptionReference>
              <wsnt:Topic Dialect="http://www.onvif.org/ver10/tev/topicExpression/ConcreteSet">tns1:RuleEngine/CellMotionDetector/Motion</wsnt:Topic>
              <wsnt:Message><tt:Message PropertyOperation="Initialized" UtcTime="2026-12-27T10:10:06Z"><tt:Data><tt:SimpleItem Value="true" Name="IsMotion"></tt:SimpleItem></tt:Data></tt:Message></wsnt:Message>
            </wsnt:NotificationMessage>
            <wsnt:NotificationMessage>
              <wsnt:Topic>tns1:RuleEngine/CellMotionDetector/Motion</wsnt:Topic>
              <wsnt:Message><tt:Message PropertyOperation="Initialized" UtcTime="2026-12-27T10:10:06Z"><tt:Data><tt:SimpleItem Value="false" Name="IsMotion"></tt:SimpleItem></tt:Data></tt:Message></wsnt:Message>
            </wsnt:NotificationMessage>
          </tev:PullMessagesResponse></SOAP-ENV:Body>
        </SOAP-ENV:Envelope>
        """
        #expect(ONVIFSOAPParser.parseMotionStates(from: Data(xml.utf8)) == [true, false])
    }

    @Test("parses Reolink doorbell Visitor and detection events")
    func parsesVisitorNotifications() {
        let xml = """
        <SOAP-ENV:Envelope xmlns:SOAP-ENV="http://www.w3.org/2003/05/soap-envelope" xmlns:tev="http://www.onvif.org/ver10/events/wsdl" xmlns:wsnt="http://docs.oasis-open.org/wsn/b-2" xmlns:tt="http://www.onvif.org/ver10/schema">
          <SOAP-ENV:Body><tev:PullMessagesResponse>
            <wsnt:NotificationMessage>
              <wsnt:Topic>tns1:RuleEngine/MyRuleDetector/Visitor</wsnt:Topic>
              <wsnt:Message><tt:Message PropertyOperation="Initialized" UtcTime="2026-12-29T12:03:11Z"><tt:Data><tt:SimpleItem Name="State" Value="false"/></tt:Data></tt:Message></wsnt:Message>
            </wsnt:NotificationMessage>
            <wsnt:NotificationMessage>
              <wsnt:Topic>tns1:RuleEngine/MyRuleDetector/PeopleDetect</wsnt:Topic>
              <wsnt:Message><tt:Message><tt:Data><tt:SimpleItem Name="State" Value="true"/></tt:Data></tt:Message></wsnt:Message>
            </wsnt:NotificationMessage>
            <wsnt:NotificationMessage>
              <wsnt:Topic>tns1:RuleEngine/MyRuleDetector/Visitor</wsnt:Topic>
              <wsnt:Message><tt:Message><tt:Data><tt:SimpleItem Name="State" Value="true"/></tt:Data></tt:Message></wsnt:Message>
            </wsnt:NotificationMessage>
            <wsnt:NotificationMessage>
              <wsnt:Topic>tns1:RuleEngine/MyRuleDetector/Visitor</wsnt:Topic>
              <wsnt:Message><tt:Message><tt:Data><tt:SimpleItem Name="State" Value="false"/></tt:Data></tt:Message></wsnt:Message>
            </wsnt:NotificationMessage>
            <wsnt:NotificationMessage>
              <wsnt:Topic>tns1:RuleEngine/CellMotionDetector/Motion</wsnt:Topic>
              <wsnt:Message><tt:Message><tt:Data><tt:SimpleItem Name="IsMotion" Value="true"/></tt:Data></tt:Message></wsnt:Message>
            </wsnt:NotificationMessage>
          </tev:PullMessagesResponse></SOAP-ENV:Body>
        </SOAP-ENV:Envelope>
        """
        let data = Data(xml.utf8)
        #expect(ONVIFSOAPParser.parseVisitorStates(from: data) == [false, true, false])
        #expect(ONVIFSOAPParser.parseMotionStates(from: data) == [true, true])
        let combined = ONVIFSOAPParser.parseNotificationStates(from: data)
        #expect(combined.visitor == [false, true, false])
        #expect(combined.motion.map(\.source) == [
            "tns1:ruleengine/myruledetector/peopledetect",
            "tns1:ruleengine/cellmotiondetector/motion",
        ])
    }

    @Test("detects SOAP faults returned with an HTTP 200 status")
    func detectsSOAPFault() {
        let xml = """
        <SOAP-ENV:Envelope xmlns:SOAP-ENV="http://www.w3.org/2003/05/soap-envelope">
          <SOAP-ENV:Body><SOAP-ENV:Fault>
            <SOAP-ENV:Code><SOAP-ENV:Value>SOAP-ENV:Sender</SOAP-ENV:Value></SOAP-ENV:Code>
            <SOAP-ENV:Reason><SOAP-ENV:Text xml:lang="en">error</SOAP-ENV:Text></SOAP-ENV:Reason>
          </SOAP-ENV:Fault></SOAP-ENV:Body>
        </SOAP-ENV:Envelope>
        """
        let data = Data(xml.utf8)
        #expect(ONVIFSOAPParser.isFault(in: data))
        #expect(ONVIFSOAPParser.faultReason(in: data) == "error")
    }
}
