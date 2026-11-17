import { IoTDataPlaneClient, PublishCommand } from '@aws-sdk/client-iot-data-plane';
import { fromInstanceMetadata } from '@smithy/credential-provider-imds';
import dotenv from 'dotenv';
dotenv.config();

let iotClient: IoTDataPlaneClient | null = null;

function getIoTClient(): IoTDataPlaneClient | null {
  // Ensure latest environment variables are loaded
  dotenv.config();

  const endpoint = process.env.AWS_IOT_ENDPOINT;
  const region = process.env.AWS_REGION || 'ap-south-1';
  
  // Specific IoT credentials if explicitly configured
  const iotAccessKey = process.env.AWS_IOT_ACCESS_KEY_ID;
  const iotSecretKey = process.env.AWS_IOT_SECRET_ACCESS_KEY;

  if (!endpoint) {
    return null;
  }

  if (!iotClient) {
    let credentialProvider: any;

    if (iotAccessKey && iotSecretKey) {
      // 1. Explicit IoT credentials
      credentialProvider = {
        accessKeyId: iotAccessKey,
        secretAccessKey: iotSecretKey,
      };
    } else {
      // 2. Chained provider: Prefer attached EC2 IAM Role (e.g. lc-platform-ec2-iot-role), fallback to env keys
      const imdsProvider = fromInstanceMetadata({ timeout: 1000, maxRetries: 0 });
      credentialProvider = async () => {
        try {
          return await imdsProvider();
        } catch {
          // If not running on EC2 (e.g. local dev), fall back to static keys in .env
          const accessKeyId = process.env.AWS_ACCESS_KEY_ID;
          const secretAccessKey = process.env.AWS_SECRET_ACCESS_KEY;
          if (accessKeyId && secretAccessKey) {
            return { accessKeyId, secretAccessKey };
          }
          throw new Error('No AWS credentials available for IoT Data Plane (neither EC2 IAM role nor access keys found)');
        }
      };
    }

    iotClient = new IoTDataPlaneClient({
      endpoint: endpoint.startsWith('https://') ? endpoint : `https://${endpoint}`,
      region,
      credentials: credentialProvider,
    });
  }

  return iotClient;
}

/**
 * Publishes an MQTT message to AWS IoT Core broker
 */
export async function publishMqttMessage(topic: string, payload: any): Promise<{ success: boolean; error?: string }> {
  try {
    const client = getIoTClient();
    const payloadStr = typeof payload === 'string' ? payload : JSON.stringify(payload);

    if (!client) {
      console.warn(`[AWS IoT MQTT] AWS_IOT_ENDPOINT not configured in environment. Topic: ${topic}. Payload: ${payloadStr}`);
      return {
        success: false,
        error: 'AWS_IOT_ENDPOINT not configured in backend environment',
      };
    }

    const command = new PublishCommand({
      topic,
      payload: Buffer.from(payloadStr),
      qos: 1,
    });

    await client.send(command);
    console.log(`[AWS IoT MQTT] Published message successfully to topic: ${topic}`);
    return { success: true };
  } catch (err: any) {
    console.error(`[AWS IoT MQTT Publish Error] Topic: ${topic}:`, err);
    return { success: false, error: err.message };
  }
}
