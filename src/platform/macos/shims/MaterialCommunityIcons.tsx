import React from 'react';
import { Text, type StyleProp, type TextStyle } from 'react-native';
import type { IconName } from '../../../components/Icon';

const GLYPH_MAP: Record<string, number> = require('react-native-vector-icons/glyphmaps/MaterialCommunityIcons.json');

interface MaterialCommunityIconsProps {
  name: IconName | string;
  size?: number;
  color?: string;
  style?: StyleProp<TextStyle>;
}

const MaterialCommunityIcons: React.FC<MaterialCommunityIconsProps> = ({
  name,
  size = 24,
  color = '#000',
  style,
}) => {
  const code = GLYPH_MAP[name];
  const glyph = typeof code === 'number' ? String.fromCodePoint(code) : '?';
  return (
    <Text
      allowFontScaling={false}
      style={[
        {
          fontFamily: 'Material Design Icons',
          fontSize: size,
          lineHeight: size,
          color,
        },
        style,
      ]}
    >
      {glyph}
    </Text>
  );
};

export default MaterialCommunityIcons;
